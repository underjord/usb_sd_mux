defmodule UsbSdMux.USB2642 do
  @moduledoc """
  Microchip USB2642 vendor SCSI commands: the I2C tunnel to the auxiliary
  bus and the SD card register reads. Byte-for-byte the 16-byte commands
  that `usbsdmux/usb2642.py` sends through `SG_IO`.
  """

  import Bitwise

  alias UsbSdMux.BOT

  @opcode 0xCF
  @i2c_write 0x23
  @i2c_write_read 0x22
  # usbsdmux always moves a full 512-byte buffer for I2C commands.
  @buffer 512
  @sd_registers %{cid: {0x18, 16}, csd: {0x1A, 16}, scr: {0x1B, 8}}

  @doc "I2C write of up to 512 bytes to 7-bit address `addr`."
  @spec i2c_write(BOT.t(), 0..127, binary()) :: :ok | {:error, term()}
  def i2c_write(%BOT{} = s, addr, data) when byte_size(data) <= @buffer do
    with {:ok, _} <- BOT.command(s, i2c_write_cdb(addr, data), {:out, data, @buffer}), do: :ok
  end

  @doc "I2C write of up to 9 bytes, repeated start, then read `read_len` bytes."
  @spec i2c_write_read(BOT.t(), 0..127, binary(), 1..512) :: {:ok, binary()} | {:error, term()}
  def i2c_write_read(%BOT{} = s, addr, write, read_len)
      when byte_size(write) <= 9 and read_len in 1..@buffer do
    case BOT.command(s, i2c_write_read_cdb(addr, write, read_len), {:in, @buffer}) do
      {:ok, <<data::binary-size(^read_len), _::binary>>} -> {:ok, data}
      {:ok, short} -> {:error, {:short_read, short}}
      err -> err
    end
  end

  @doc """
  Read an SD card register (`:cid`, `:csd` or `:scr`). Only meaningful in
  host mode, once `BOT.wait_ready/3` has seen the card. Retries while the
  reader reports failure, like usbsdmux does: 5 retries, 500 ms apart.
  """
  @spec read_sd_register(BOT.t(), :cid | :csd | :scr, non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  def read_sd_register(%BOT{} = s, name, retries \\ 5) do
    {reg, size} = Map.fetch!(@sd_registers, name)

    case BOT.command(s, sd_register_cdb(reg, size), {:in, size}) do
      {:ok, <<data::binary-size(^size)>>} ->
        {:ok, data}

      {:error, {:command_failed, _}} when retries > 0 ->
        Process.sleep(500)
        read_sd_register(s, name, retries - 1)

      {:ok, short} ->
        {:error, {:short_read, short}}

      err ->
        err
    end
  end

  @doc false
  def i2c_write_cdb(addr, data),
    do: BOT.pad(<<@opcode, @i2c_write, addr <<< 1 &&& 0xFF, 0, byte_size(data)::16, 0>>, 16)

  @doc false
  def i2c_write_read_cdb(addr, write, read_len) do
    w = addr <<< 1 &&& 0xFF
    BOT.pad(<<@opcode, @i2c_write_read, w, w + 1, read_len::16, byte_size(write), write::binary>>, 16)
  end

  @doc false
  def sd_register_cdb(reg, size), do: BOT.pad(<<@opcode, reg, 0, 0, size>>, 16)
end
