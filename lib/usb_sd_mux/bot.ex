defmodule UsbSdMux.BOT do
  @moduledoc """
  USB Mass Storage Bulk-Only Transport (BOT) over `BodgeUSB`.

  The kernel's `usb-storage` driver owns the mass-storage interface, so a
  session detaches it, claims the interface, and asks the kernel to bind a
  driver again when the session ends. That makes the kernel probe the card
  reader again and recreate `/dev/sdX`.

  Each command is a 31-byte Command Block Wrapper (CBW) on bulk OUT, an
  optional data phase, and a 13-byte Command Status Wrapper (CSW) on bulk IN.
  """

  import Bitwise

  alias BodgeUSB.Descriptor

  @enforce_keys [:dev, :iface, :ep_in, :ep_out]
  defstruct [:dev, :iface, :ep_in, :ep_out, usb: BodgeUSB]

  @type t :: %__MODULE__{dev: term(), iface: byte(), ep_in: byte(), ep_out: byte(), usb: module()}
  @type direction :: {:in, non_neg_integer()} | {:out, binary(), non_neg_integer()}

  @mass_storage_class 0x08
  @bulk_only_protocol 0x50
  @timeout 3000

  @doc "Find the BOT interface and its bulk endpoints: `{:ok, {iface, ep_in, ep_out}}`."
  @spec find_interface(Descriptor.Device.t()) ::
          {:ok, {byte(), byte(), byte()}} | {:error, :no_bot_interface}
  def find_interface(%Descriptor.Device{configurations: configs}) do
    configs
    |> Enum.flat_map(& &1.interfaces)
    |> Enum.find_value({:error, :no_bot_interface}, fn iface ->
      ep_in = bulk_endpoint(iface, :in)
      ep_out = bulk_endpoint(iface, :out)

      if iface.class == @mass_storage_class and iface.protocol == @bulk_only_protocol and
           iface.alternate_setting == 0 and ep_in != nil and ep_out != nil do
        {:ok, {iface.number, ep_in.address, ep_out.address}}
      end
    end)
  end

  defp bulk_endpoint(iface, dir),
    do: Enum.find(iface.endpoints, &(&1.transfer_type == :bulk and &1.direction == dir))

  @doc """
  Run `fun` with a claimed BOT interface, detaching the kernel driver first.

  Options:

    * `:reattach` - when `true` (the default), ask the kernel to bind a driver
      to the interface when the session ends, even if `fun` raises, and whether
      or not one was bound at the start. That also repairs an interface left
      unbound by an earlier crash. When `false`, leave it unbound, which keeps
      the kernel away from the card after raw disk access.
    * `:usb` - the module implementing the BodgeUSB calls used here (default
      `BodgeUSB`). Tests pass a simulated device.
  """
  @spec with_session(BodgeUSB.DeviceRef.t(), keyword(), (t() -> result)) :: result | {:error, term()}
        when result: term()
  def with_session(%BodgeUSB.DeviceRef{descriptor: {:ok, desc}} = ref, opts \\ [], fun) do
    usb = Keyword.get(opts, :usb, BodgeUSB)
    reattach? = Keyword.get(opts, :reattach, true)

    with {:ok, {iface, ep_in, ep_out}} <- find_interface(desc),
         {:ok, dev} <- usb.open(ref) do
      try do
        detach_kernel_driver(usb, dev, iface)

        try do
          with :ok <- usb.claim_interface(dev, iface) do
            try do
              fun.(%__MODULE__{dev: dev, iface: iface, ep_in: ep_in, ep_out: ep_out, usb: usb})
            after
              usb.release_interface(dev, iface)
            end
          end
        after
          # {:error, :ebusy} when a driver is already bound, which is harmless.
          # That includes another process holding the interface through usbfs.
          if reattach?, do: usb.attach_driver(dev, iface)
        end
      after
        usb.close(dev)
      end
    end
  end

  defp detach_kernel_driver(usb, dev, iface) do
    case usb.get_driver(dev, iface) do
      {:ok, "usbfs"} -> :ok
      {:ok, _driver} -> usb.detach_driver(dev, iface)
      {:error, _no_driver} -> :ok
    end
  end

  @doc """
  Send one SCSI command. Returns `{:ok, data}` for IN commands, `{:ok, nil}`
  for OUT commands, `{:error, {:command_failed, residue}}` when the device
  reports failure, or another `{:error, reason}` after reset recovery.

  The CBW's command length is `byte_size(cdb)`, as the kernel sends it.
  """
  @spec command(t(), binary(), direction(), timeout()) :: {:ok, binary() | nil} | {:error, term()}
  def command(%__MODULE__{} = s, cdb, dir, timeout \\ @timeout) when byte_size(cdb) in 1..16 do
    tag = :erlang.unique_integer([:positive]) &&& 0xFFFFFFFF

    {flag, length} =
      case dir do
        {:in, len} -> {:in, len}
        {:out, _data, len} -> {:out, len}
      end

    result =
      with {:ok, 31} <- s.usb.bulk_out(s.dev, s.ep_out, encode_cbw(tag, length, flag, cdb), @timeout),
           {:ok, data} <- data_phase(s, dir, timeout),
           {:ok, raw} <- read_csw(s, timeout),
           {:ok, csw} <- decode_csw(raw) do
        check_csw(csw, tag, data)
      end

    case result do
      {:ok, _} = ok ->
        ok

      {:error, {:command_failed, _}} = err ->
        err

      {:error, _} = err ->
        reset_recovery(s)
        err
    end
  end

  # BOT spec 6.7.2/6.7.3: when the device moves less data than the CBW
  # announced, it may STALL the data endpoint. The host clears the halt and
  # reads the CSW. A stalled CSW read gets one clear-halt and retry. The
  # kernel's usb-storage does the same, which is why SG_IO never shows it.
  # A zero-length command (TEST UNIT READY) has no data phase at all.
  defp data_phase(_s, {:in, 0}, _timeout), do: {:ok, <<>>}

  defp data_phase(s, {:in, len}, timeout) do
    case s.usb.bulk_in(s.dev, s.ep_in, len, timeout) do
      {:error, :epipe} ->
        s.usb.clear_halt(s.dev, s.ep_in)
        {:ok, <<>>}

      other ->
        other
    end
  end

  defp data_phase(_s, {:out, _data, 0}, _timeout), do: {:ok, nil}

  defp data_phase(s, {:out, data, len}, timeout) do
    case s.usb.bulk_out(s.dev, s.ep_out, pad(data, len), timeout) do
      {:ok, _} ->
        {:ok, nil}

      {:error, :epipe} ->
        s.usb.clear_halt(s.dev, s.ep_out)
        {:ok, nil}

      err ->
        err
    end
  end

  defp read_csw(s, timeout) do
    case s.usb.bulk_in(s.dev, s.ep_in, 13, timeout) do
      {:error, :epipe} ->
        s.usb.clear_halt(s.dev, s.ep_in)
        s.usb.bulk_in(s.dev, s.ep_in, 13, timeout)

      other ->
        other
    end
  end

  defp check_csw(%{tag: tag, status: 0}, tag, data), do: {:ok, data}
  defp check_csw(%{tag: tag, status: 1, residue: r}, tag, _), do: {:error, {:command_failed, r}}
  defp check_csw(%{tag: tag, status: 2}, tag, _), do: {:error, :phase_error}
  defp check_csw(%{tag: tag, status: other}, tag, _), do: {:error, {:bad_status, other}}
  defp check_csw(%{tag: other}, tag, _), do: {:error, {:tag_mismatch, other, tag}}

  @doc "Bulk-Only Mass Storage Reset, then clear both bulk endpoints."
  @spec reset_recovery(t()) :: :ok
  def reset_recovery(%__MODULE__{} = s) do
    _ = s.usb.control_transfer(s.dev, 0x21, 0xFF, 0, s.iface, <<>>, @timeout)
    _ = s.usb.clear_halt(s.dev, s.ep_in)
    _ = s.usb.clear_halt(s.dev, s.ep_out)
    :ok
  end

  @doc """
  SCSI TEST UNIT READY. Returns `:ok`, or `{:error, {:not_ready, sense}}`
  with the sense data from a follow-up REQUEST SENSE, which also clears a
  pending UNIT ATTENTION.
  """
  @spec test_unit_ready(t()) :: :ok | {:error, term()}
  def test_unit_ready(%__MODULE__{} = s) do
    case command(s, <<0x00, 0, 0, 0, 0, 0>>, {:in, 0}) do
      {:ok, _} -> :ok
      {:error, {:command_failed, _}} -> with {:ok, sense} <- request_sense(s), do: {:error, {:not_ready, sense}}
      err -> err
    end
  end

  @doc """
  Poll TEST UNIT READY until the reader has brought the card up.

  With `usb-storage` bound, the kernel's `sd` driver does this polling. With
  it detached nobody does, and the reader never initialises a newly
  connected card. The first poll after the card appears reports UNIT
  ATTENTION (sense key 6, ASC 0x28 "not ready to ready change"). REQUEST
  SENSE clears that, so retry at once. Otherwise poll every `poll_ms`
  until `timeout_ms`. A real FAST reported ready about 1.0-1.3 s after
  switching to host. Each poll is two cheap commands, so polling hard costs
  little and returns as soon as the card is up.
  """
  @spec wait_ready(t(), non_neg_integer(), non_neg_integer()) :: :ok | {:error, term()}
  def wait_ready(%__MODULE__{} = s, timeout_ms \\ 5000, poll_ms \\ 10) do
    wait_ready_until(s, System.monotonic_time(:millisecond) + timeout_ms, poll_ms)
  end

  defp wait_ready_until(s, deadline, poll_ms) do
    case test_unit_ready(s) do
      :ok ->
        :ok

      {:error, {:not_ready, sense}} ->
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            {:error, {:card_not_ready, sense}}

          sense.key == 0x6 ->
            wait_ready_until(s, deadline, poll_ms)

          true ->
            Process.sleep(poll_ms)
            wait_ready_until(s, deadline, poll_ms)
        end

      err ->
        err
    end
  end

  @doc "SCSI REQUEST SENSE, fixed format: sense key, ASC and ASCQ."
  @spec request_sense(t()) :: {:ok, %{key: 0..15, asc: byte(), ascq: byte()}} | {:error, term()}
  def request_sense(%__MODULE__{} = s) do
    case command(s, <<0x03, 0, 0, 0, 18, 0>>, {:in, 18}) do
      {:ok, data} -> decode_sense(data)
      err -> err
    end
  end

  @doc false
  def decode_sense(<<_, _, key, _::binary-9, asc, ascq, _::binary>>),
    do: {:ok, %{key: key &&& 0x0F, asc: asc, ascq: ascq}}

  def decode_sense(short), do: {:error, {:short_sense, short}}

  @doc "Standard SCSI INQUIRY: vendor, product and revision strings."
  @spec inquiry(t()) :: {:ok, %{vendor: String.t(), product: String.t(), revision: String.t()}} | {:error, term()}
  def inquiry(%__MODULE__{} = s) do
    case command(s, <<0x12, 0, 0, 0, 36, 0>>, {:in, 36}) do
      {:ok, data} -> decode_inquiry(data)
      err -> err
    end
  end

  @doc false
  def decode_inquiry(<<_::binary-8, vendor::binary-8, product::binary-16, rev::binary-4, _::binary>>),
    do: {:ok, %{vendor: scsi_string(vendor), product: scsi_string(product), revision: scsi_string(rev)}}

  def decode_inquiry(short), do: {:error, {:short_inquiry, short}}

  # INQUIRY strings are space padded per SPC, but the USB2642 NUL-pads too
  # ("sdFST HS-SD/MMC\0"). Cut at the first NUL like the kernel does for sysfs.
  defp scsi_string(field), do: field |> :binary.split(<<0>>) |> hd() |> String.trim()

  @doc false
  def encode_cbw(tag, length, direction, cdb) when byte_size(cdb) in 1..16 do
    flags = if direction == :in, do: 0x80, else: 0x00
    <<"USBC", tag::little-32, length::little-32, flags, 0, byte_size(cdb), pad(cdb, 16)::binary>>
  end

  @doc false
  def decode_csw(<<"USBS", tag::little-32, residue::little-32, status>>),
    do: {:ok, %{tag: tag, residue: residue, status: status}}

  def decode_csw(other), do: {:error, {:bad_csw, other}}

  @doc false
  def pad(bin, size), do: bin <> :binary.copy(<<0>>, size - byte_size(bin))
end
