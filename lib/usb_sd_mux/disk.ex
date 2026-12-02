defmodule UsbSdMux.Disk do
  @moduledoc """
  Raw block access to the card over the same Bulk-Only Transport, with
  SCSI READ CAPACITY(10), READ(10) and WRITE(10).

  Use it on hosts whose kernel lacks `usb-storage` or `sd`, or to keep the
  kernel away from the card. Get one with `UsbSdMux.with_raw_disk/3`, which
  only works in host mode.

  Commands carry at most `:max_blocks` blocks: default 2048, i.e. 1 MiB at
  512-byte blocks. The kernel's `usb-storage` caps the FAST's reader at 240
  (`max_hw_sectors_kb` 120) as a generic precaution, but 1 MiB commands wrote
  and read back correctly on a real FAST. Fewer, larger commands mean fewer
  turnarounds: over USB/IP writes went from 1.8 to 7.8 MB/s. Pass
  `max_blocks: 240` to match the kernel.
  """

  alias UsbSdMux.BOT

  @enforce_keys [:bot, :block_size, :block_count]
  defstruct [:bot, :block_size, :block_count, max_blocks: 2048]

  @type t :: %__MODULE__{
          bot: BOT.t(),
          block_size: pos_integer(),
          block_count: non_neg_integer(),
          max_blocks: pos_integer()
        }

  @read_capacity_10 0x25
  @read_10 0x28
  @write_10 0x2A
  # Per-command transfer timeout: generous enough for a slow card's writes.
  @io_timeout 10_000

  @doc false
  @spec open(BOT.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(%BOT{} = bot, opts \\ []) do
    with :ok <- BOT.wait_ready(bot),
         {:ok, <<last_lba::32, block_size::32>>} <- BOT.command(bot, <<@read_capacity_10, 0::72>>, {:in, 8}) do
      {:ok,
       %__MODULE__{
         bot: bot,
         block_size: block_size,
         block_count: last_lba + 1,
         max_blocks: Keyword.get(opts, :max_blocks, 2048)
       }}
    else
      {:ok, other} -> {:error, {:bad_capacity, other}}
      err -> err
    end
  end

  @doc "Card size in bytes."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{} = d), do: d.block_size * d.block_count

  @doc "Read `count` blocks starting at block `lba`."
  @spec read(t(), non_neg_integer(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  def read(%__MODULE__{} = d, lba, count) when is_integer(lba) and is_integer(count) do
    if lba < 0 or count < 0 or lba + count > d.block_count do
      {:error, :out_of_range}
    else
      chunks(lba, count, d.max_blocks)
      |> Enum.reduce_while({:ok, []}, fn {l, c}, {:ok, acc} ->
        bytes = c * d.block_size

        case BOT.command(d.bot, rw_cdb(@read_10, l, c), {:in, bytes}, @io_timeout) do
          {:ok, data} when byte_size(data) == bytes -> {:cont, {:ok, [acc, data]}}
          {:ok, short} -> {:halt, {:error, {:short_read, l, byte_size(short)}}}
          err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
        err -> err
      end
    end
  end

  @doc "Write `data`, a whole number of blocks, starting at block `lba`."
  @spec write(t(), non_neg_integer(), binary()) :: :ok | {:error, term()}
  def write(%__MODULE__{} = d, lba, data) when is_integer(lba) and is_binary(data) do
    count = div(byte_size(data), d.block_size)

    cond do
      rem(byte_size(data), d.block_size) != 0 ->
        {:error, :unaligned}

      lba < 0 or lba + count > d.block_count ->
        {:error, :out_of_range}

      true ->
        chunks(lba, count, d.max_blocks)
        |> Enum.reduce_while(:ok, fn {l, c}, :ok ->
          piece = binary_part(data, (l - lba) * d.block_size, c * d.block_size)

          case BOT.command(d.bot, rw_cdb(@write_10, l, c), {:out, piece, byte_size(piece)}, @io_timeout) do
            {:ok, _} -> {:cont, :ok}
            err -> {:halt, err}
          end
        end)
    end
  end

  @doc """
  Write an enumerable of binaries (for example `File.stream!(image, 1_048_576)`)
  starting at block `lba`. The final partial block is zero-padded. Returns
  the number of blocks written.
  """
  @spec write_stream(t(), Enumerable.t(), non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def write_stream(%__MODULE__{} = d, enumerable, lba \\ 0) do
    with {:ok, at} <- each_block_run(d, enumerable, lba, &write(d, &1, &2)), do: {:ok, at - lba}
  end

  @doc """
  Read back what `write_stream/3` wrote from the same enumerable, zero
  padding included. Returns `{:error, {:mismatch, lba}}` with the first
  block that differs.
  """
  @spec verify_stream(t(), Enumerable.t(), non_neg_integer()) :: :ok | {:error, term()}
  def verify_stream(%__MODULE__{} = d, enumerable, lba \\ 0) do
    with {:ok, _at} <- each_block_run(d, enumerable, lba, &compare(d, &1, &2)), do: :ok
  end

  defp compare(d, lba, expected) do
    case read(d, lba, div(byte_size(expected), d.block_size)) do
      {:ok, ^expected} -> :ok
      {:ok, actual} -> {:error, {:mismatch, lba + first_difference(actual, expected, d.block_size)}}
      err -> err
    end
  end

  # actual and expected are the same size and differ somewhere.
  defp first_difference(actual, expected, bs, i \\ 0) do
    if binary_part(actual, i * bs, bs) == binary_part(expected, i * bs, bs),
      do: first_difference(actual, expected, bs, i + 1),
      else: i
  end

  # Regroup an enumerable of binaries into runs of up to max_blocks whole
  # blocks, zero-padding the last block, and call fun.(lba, run) for each.
  # Returns the block after the last one.
  defp each_block_run(d, enumerable, lba, fun) do
    run_bytes = d.max_blocks * d.block_size

    result =
      Enum.reduce_while(enumerable, {:ok, lba, <<>>}, fn bin, {:ok, at, buf} ->
        buf = buf <> bin
        full = byte_size(buf) - rem(byte_size(buf), run_bytes)
        <<now::binary-size(^full), rest::binary>> = buf

        case if(full > 0, do: fun.(at, now), else: :ok) do
          :ok -> {:cont, {:ok, at + div(full, d.block_size), rest}}
          err -> {:halt, err}
        end
      end)

    with {:ok, at, rest} <- result do
      if rest == <<>> do
        {:ok, at}
      else
        padded = BOT.pad(rest, byte_size(rest) + rem(d.block_size - rem(byte_size(rest), d.block_size), d.block_size))
        with :ok <- fun.(at, padded), do: {:ok, at + div(byte_size(padded), d.block_size)}
      end
    end
  end

  @doc false
  def rw_cdb(opcode, lba, count), do: <<opcode, 0, lba::32, 0, count::16, 0>>

  @doc false
  def chunks(_lba, 0, _max), do: []

  def chunks(lba, count, max) do
    c = min(count, max)
    [{lba, c} | chunks(lba + c, count - c, max)]
  end
end
