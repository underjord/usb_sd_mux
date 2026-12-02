defmodule UsbSdMux.FakeUSB do
  @moduledoc false
  # A simulated USB-SD-Mux FAST behind the subset of the BodgeUSB API that
  # UsbSdMux calls. One Agent holds the device: kernel driver binding, the
  # Bulk-Only Transport state machine, the TCA6408 registers, and the card.
  #
  # Like the real FAST:
  #   * I2C reads return 1 byte against a 512-byte request, then STALL the
  #     CSW read once.
  #   * Power-on registers: all pins inputs (config 0xFF), pulled to DUT.
  #   * Switching to host makes the first TEST UNIT READY report UNIT
  #     ATTENTION; SD register reads fail until a TEST UNIT READY succeeded.
  #
  # Faults are injected with inject/2 and apply to the next matching CBW:
  #   :bad_tag, :csw_timeout, :stall_data_in, :phase_error, :engine_dies
  #
  # The device handle passed around is {agent, generation}. :engine_dies
  # marks the current generation dead, so every later call on it exits, like
  # GenServer.call to a dead bodge_usb engine. open/1 hands out a new one.

  import Bitwise

  @block 512

  def start(opts \\ []) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          gen: 0,
          dead: MapSet.new(),
          driver: Keyword.get(opts, :driver, "usb-storage"),
          # A preexisting usbfs binding belongs to some other process.
          claimed_by: if(Keyword.get(opts, :driver) == "usbfs", do: :other),
          kernel_has_storage: Keyword.get(opts, :kernel_has_storage, true),
          sysfs_iface: Keyword.get(opts, :sysfs_iface),
          pending: nil,
          faults: [],
          calls: [],
          regs: %{0 => 0x09, 1 => 0xFF, 2 => 0x00, 3 => 0xFF},
          ua_pending: false,
          card_ready: false,
          blocks: Keyword.get(opts, :blocks, 2048),
          card: %{},
          model: Keyword.get(opts, :model, "sdFST HS-SD/MMC")
        }
      end)

    sync_sysfs_driver(Agent.get(agent, & &1))
    agent
  end

  # The DeviceRef that list_devices/0 reports, pointing at the agent.
  def device_ref(agent, busnum \\ 1, devnum \\ 3) do
    iface = %BodgeUSB.Descriptor.Interface{
      number: 0,
      alternate_setting: 0,
      class: 0x08,
      subclass: 0x06,
      protocol: 0x50,
      endpoints: [
        %BodgeUSB.Descriptor.Endpoint{address: 0x02, direction: :out, transfer_type: :bulk},
        %BodgeUSB.Descriptor.Endpoint{address: 0x82, direction: :in, transfer_type: :bulk}
      ]
    }

    desc = %BodgeUSB.Descriptor.Device{configurations: [%BodgeUSB.Descriptor.Configuration{interfaces: [iface]}]}
    %BodgeUSB.DeviceRef{bus: busnum, address: devnum, path: agent, descriptor: {:ok, desc}}
  end

  def inject(agent, fault), do: Agent.update(agent, &%{&1 | faults: &1.faults ++ [fault]})

  # The device is gone: every call on an open handle fails like usbfs does.
  def unplug(agent), do: Agent.update(agent, &Map.put(&1, :unplugged, true))
  def calls(agent), do: Agent.get(agent, &Enum.reverse(&1.calls))
  def driver(agent), do: Agent.get(agent, & &1.driver)
  def regs(agent), do: Agent.get(agent, & &1.regs)
  def block(agent, lba), do: Agent.get(agent, &block_data(&1, lba))
  def set_driver(agent, driver), do: Agent.update(agent, &sync_sysfs_driver(%{&1 | driver: driver}))

  # ---- the BodgeUSB surface -------------------------------------------------

  def list_devices do
    case Application.get_env(:usb_sd_mux, :fake_usb) do
      nil -> []
      {agent, busnum, devnum} -> [device_ref(agent, busnum, devnum)]
    end
  end

  def open(%BodgeUSB.DeviceRef{path: agent}) do
    gen = Agent.get_and_update(agent, &{&1.gen + 1, %{&1 | gen: &1.gen + 1}})
    record(agent, :open)
    {:ok, {agent, gen}}
  end

  def close({agent, _gen}), do: record(agent, :close)

  def get_driver(dev, _iface) do
    op(dev, :get_driver, fn st -> {if(st.driver, do: {:ok, st.driver}, else: {:error, :enodata}), st} end)
  end

  def detach_driver(dev, _iface) do
    op(dev, :detach_driver, fn
      %{driver: nil} = st -> {{:error, :enodata}, st}
      st -> {:ok, sync_sysfs_driver(%{st | driver: nil})}
    end)
  end

  # usbfs claims belong to one handle; another handle's claim gets EBUSY.
  def claim_interface({_agent, gen} = dev, _iface) do
    op(dev, :claim_interface, fn
      %{driver: nil} = st -> {:ok, sync_sysfs_driver(%{st | driver: "usbfs", claimed_by: gen})}
      %{driver: "usbfs", claimed_by: ^gen} = st -> {:ok, st}
      st -> {{:error, :ebusy}, st}
    end)
  end

  def release_interface({_agent, gen} = dev, _iface) do
    op(dev, :release_interface, fn
      %{driver: "usbfs", claimed_by: ^gen} = st -> {:ok, sync_sysfs_driver(%{st | driver: nil, claimed_by: nil})}
      st -> {{:error, :einval}, st}
    end)
  end

  def attach_driver(dev, _iface) do
    op(dev, :attach_driver, fn
      %{driver: nil, kernel_has_storage: true} = st -> {:ok, sync_sysfs_driver(%{st | driver: "usb-storage"})}
      %{driver: nil} = st -> {:ok, st}
      st -> {{:error, :ebusy}, st}
    end)
  end

  def clear_halt(dev, ep), do: op(dev, {:clear_halt, ep}, fn st -> {:ok, st} end)

  def control_transfer(dev, request_type, request, _value, index, _data, _timeout) do
    op(dev, {:control, request_type, request, index}, fn st -> {{:ok, 0}, %{st | pending: nil}} end)
  end

  def bulk_out(dev, ep, data, _timeout) do
    data = IO.iodata_to_binary(data)

    op(dev, {:bulk_out, ep, byte_size(data)}, fn st ->
      case {data, st.pending} do
        {<<"USBC", tag::little-32, len::little-32, flags, _lun, cb_len, cdb16::binary-16>>, _} ->
          cdb = binary_part(cdb16, 0, cb_len)
          {fault, st} = take_fault(st)
          dir = if len == 0, do: :none, else: if((flags &&& 0x80) != 0, do: :in, else: :out)
          pending = %{tag: tag, len: len, dir: dir, cdb: cdb, fault: fault, phase: :data, status: 0, data: <<>>}

          if fault == :engine_dies do
            # The kernel drops the dead engine's usbfs claim only when its file
            # descriptor closes, a little later.
            {agent, gen} = dev

            spawn(fn ->
              Process.sleep(200)
              Agent.update(agent, &release_claim(&1, gen))
            end)

            {{:ok, 31}, %{st | dead: MapSet.put(st.dead, gen), pending: nil}}
          else
            st = %{st | pending: pending}
            st = if dir in [:in, :none], do: execute(st, nil), else: st
            {{:ok, 31}, st}
          end

        {_, %{phase: :data, dir: :out}} ->
          {{:ok, byte_size(data)}, execute(st, data)}
      end
    end)
  end

  def bulk_in(dev, ep, len, _timeout) do
    op(dev, {:bulk_in, ep, len}, fn st ->
      p = st.pending

      cond do
        p == nil ->
          {{:error, :timeout}, st}

        p.phase == :data_in and p.fault == :stall_data_in ->
          {{:error, :epipe}, put_pending(st, phase: :csw, fault: nil)}

        p.phase == :data_in ->
          sent = binary_part(p.data, 0, min(len, byte_size(p.data)))
          # Short data: stall the CSW read once, as the real FAST does.
          stall? = byte_size(sent) < p.len
          {{:ok, sent}, put_pending(st, phase: :csw, residue: p.len - byte_size(sent), stall_csw: stall?)}

        p.phase == :csw and Map.get(p, :stall_csw, false) ->
          {{:error, :epipe}, put_pending(st, stall_csw: false)}

        p.phase == :csw and p.fault == :csw_timeout ->
          {{:error, :timeout}, %{st | pending: nil}}

        p.phase == :csw ->
          tag = if p.fault == :bad_tag, do: p.tag + 1, else: p.tag
          status = if p.fault == :phase_error, do: 2, else: p.status
          residue = Map.get(p, :residue, 0)
          {{:ok, <<"USBS", tag::little-32, residue::little-32, status>>}, %{st | pending: nil}}
      end
    end)
  end

  # ---- device behaviour -----------------------------------------------------

  defp execute(st, data_out) do
    p = st.pending
    {status, data, st} = handle(p.cdb, data_out, st)
    phase = if p.dir == :in, do: :data_in, else: :csw
    put_pending(st, phase: phase, status: status, data: data || <<>>)
  end

  # INQUIRY
  defp handle(<<0x12, _::binary>>, _, st),
    do: {0, <<0::64, "LinuxAut", pad16(st.model)::binary, "2.09">>, st}

  # TEST UNIT READY
  defp handle(<<0x00, _::binary>>, _, st) do
    cond do
      mode(st) != :host -> {1, nil, Map.put(st, :sense, {2, 0x3A})}
      st.ua_pending -> {1, nil, %{st | ua_pending: false} |> Map.put(:sense, {6, 0x28})}
      true -> {0, nil, %{st | card_ready: true}}
    end
  end

  # REQUEST SENSE
  defp handle(<<0x03, _::binary>>, _, st) do
    {key, asc} = Map.get(st, :sense, {0, 0})
    {0, <<0x70, 0, key, 0::72, asc, 0, 0::32>>, Map.delete(st, :sense)}
  end

  # I2C write-read to the TCA6408 at 0x20: read a register.
  defp handle(<<0xCF, 0x22, 0x40, 0x41, 0, 1, 1, reg, _::binary>>, _, st),
    do: {0, <<read_reg(st, reg)>>, st}

  # I2C write to the TCA6408: register, value.
  defp handle(<<0xCF, 0x23, 0x40, _::binary>>, <<reg, value, _::binary>>, st) do
    was_host = mode(st) == :host
    st = %{st | regs: Map.put(st.regs, reg, value)}
    now_host = mode(st) == :host
    st = if now_host and not was_host, do: %{st | ua_pending: true, card_ready: false}, else: st
    {0, nil, st}
  end

  # SD register reads: need host mode and a card the reader brought up.
  defp handle(<<0xCF, reg, 0, 0, size, _::binary>>, _, st) when reg in [0x18, 0x1A, 0x1B] do
    if mode(st) == :host and st.card_ready do
      {0, sd_register(reg, size), st}
    else
      {1, nil, st}
    end
  end

  # READ CAPACITY(10)
  defp handle(<<0x25, _::binary>>, _, st) do
    if mode(st) == :host and st.card_ready, do: {0, <<st.blocks - 1::32, @block::32>>, st}, else: {1, nil, st}
  end

  # READ(10)
  defp handle(<<0x28, 0, lba::32, 0, count::16, 0>>, _, st) do
    {0, IO.iodata_to_binary(for(l <- lba..(lba + count - 1)//1, do: block_data(st, l))), st}
  end

  # WRITE(10)
  defp handle(<<0x2A, 0, lba::32, 0, count::16, 0>>, data, st) do
    card =
      Enum.reduce(0..(count - 1)//1, st.card, fn i, card ->
        Map.put(card, lba + i, binary_part(data, i * @block, @block))
      end)

    {0, nil, %{st | card: card}}
  end

  defp handle(_cdb, _data, st), do: {1, nil, st}

  # Input register: output pins read back what is driven, input pins the
  # pull-resistor default (DUT, card "removed" from the reader).
  defp read_reg(st, 0), do: (st.regs[1] &&& bnot(st.regs[3]) &&& 0xFF) ||| (0x09 &&& st.regs[3])
  defp read_reg(st, reg), do: Map.get(st.regs, reg, 0)

  defp mode(st), do: UsbSdMux.Fast.decode_mode(read_reg(st, 0))

  defp sd_register(0x18, _), do: Base.decode16!("035344534130384780D0F1CCF4016400")
  defp sd_register(0x1A, _), do: Base.decode16!("400E00325B5900003B377F800A404000")
  defp sd_register(0x1B, _), do: Base.decode16!("0235844300000000")

  defp block_data(st, lba), do: Map.get_lazy(st.card, lba, fn -> pattern(lba) end)
  def pattern(lba), do: :binary.copy(:crypto.hash(:md5, <<lba::32>>), div(@block, 16))

  defp pad16(s), do: s <> :binary.copy(<<0>>, 16 - byte_size(s))

  # ---- plumbing -------------------------------------------------------------

  defp op({agent, gen}, call, fun) do
    result =
      Agent.get_and_update(agent, fn st ->
        st = %{st | calls: [call | st.calls]}

        cond do
          MapSet.member?(st.dead, gen) -> {:dead, st}
          Map.get(st, :unplugged, false) -> {{:error, :enodev}, st}
          true -> fun.(st)
        end
      end)

    if result == :dead, do: exit({:noproc, {GenServer, :call, [{agent, gen}]}}), else: result
  end

  defp record(agent, call), do: Agent.update(agent, &%{&1 | calls: [call | &1.calls]})

  defp release_claim(%{driver: "usbfs", claimed_by: gen} = st, gen),
    do: sync_sysfs_driver(%{st | driver: nil, claimed_by: nil})

  defp release_claim(st, _gen), do: st

  defp take_fault(%{faults: [f | rest]} = st), do: {f, %{st | faults: rest}}
  defp take_fault(st), do: {nil, st}

  defp put_pending(st, kv), do: %{st | pending: Enum.into(kv, st.pending)}

  defp sync_sysfs_driver(%{sysfs_iface: nil} = st), do: st

  defp sync_sysfs_driver(%{sysfs_iface: dir} = st) do
    link = Path.join(dir, "driver")
    File.rm(link)
    if st.driver, do: File.ln_s!("../../../bus/usb/drivers/" <> st.driver, link)
    st
  end
end
