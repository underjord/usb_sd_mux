defmodule UsbSdMux.Server do
  @moduledoc false
  # One process per mux (see UsbSdMux for the public API). It serialises all
  # access, caches the mode, refuses to tear down a block device that is in
  # use, and puts the kernel driver back when a session, the process, or an
  # earlier crash left the card reader without one.

  use GenServer

  require Logger

  alias UsbSdMux.{BOT, Disk, Fast, Sysfs}

  @open_grace_ms 3000
  @poll_ms 20

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    serial = Keyword.fetch!(opts, :serial)
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, via(serial)))
  end

  def child_spec(opts) do
    %{id: {__MODULE__, Keyword.fetch!(opts, :serial)}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc false
  def via(serial), do: {:via, Registry, {UsbSdMux.Registry, serial}}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      serial: Keyword.fetch!(opts, :serial),
      root: Keyword.get(opts, :root, "/"),
      usb: Keyword.get(opts, :usb, BodgeUSB),
      mux: nil,
      mode: :unknown,
      hotplug: nil,
      subscribers: %{},
      # :absent once we've seen that no kernel driver binds (no usb-storage).
      kernel_driver: :unknown,
      # Set by a raw disk session with reattach: false, until the next session.
      keep_detached: false,
      # The current USB device instance, once its model check and power-on
      # fix-up have run: %{key: {busnum, devnum, sysfs_path}, ref: DeviceRef}.
      # The expander only resets on power loss, which re-enumerates the device
      # and so changes the key.
      device: nil,
      power_down_ms: Keyword.get(opts, :power_down_ms, 1000)
    }

    state = if Keyword.get(opts, :hotplug, true), do: start_hotplug(state), else: state
    {:ok, state |> refresh() |> repair_driver()}
  end

  defp start_hotplug(state) do
    case BodgeUSB.watch_hotplug(notify: self()) do
      {:ok, pid} ->
        %{state | hotplug: pid}

      {:error, reason} ->
        Logger.debug("usb_sd_mux: no hotplug events (#{inspect(reason)}), checking sysfs on each call")
        state
    end
  end

  # ---- calls ----------------------------------------------------------------

  @impl true
  def handle_call(:status, _from, state) do
    state = refresh(state)
    {:reply, status(state), state}
  end

  def handle_call({:mode, opts}, _from, state) do
    state = refresh(state)

    if state.mode != :unknown and not Keyword.get(opts, :refresh, false) do
      {:reply, {:ok, state.mode}, state}
    else
      run(state, opts, &Fast.mode/1, fn {:ok, mode}, st -> %{st | mode: mode} end)
    end
  end

  def handle_call({:switch, target, opts}, _from, state) do
    switch_opts = [power_down_ms: Keyword.get(opts, :power_down_ms, state.power_down_ms)]
    run(state, opts, &Fast.switch(&1, target, switch_opts), fn :ok, st -> %{st | mode: target} end)
  end

  def handle_call({:flash, source, opts}, _from, state) do
    then = Keyword.get(opts, :then, :dut)
    power_down = [power_down_ms: Keyword.get(opts, :power_down_ms, state.power_down_ms)]

    flash = fn bot ->
      with {:ok, out} <- Fast.output(bot),
           {:ok, out} <- Fast.switch_from(bot, :host, [output: out] ++ power_down),
           {:ok, disk} <- Disk.open(bot, opts),
           {write_us, {:ok, blocks}} <- :timer.tc(fn -> Disk.write_stream(disk, source.(), 0) end),
           {verify_us, :ok} <- :timer.tc(fn -> maybe_verify(disk, source, opts) end),
           {:ok, _out} <- Fast.switch_from(bot, then, [output: out] ++ power_down) do
        {:ok,
         %{
           blocks: blocks,
           bytes: blocks * disk.block_size,
           write_ms: div(write_us, 1000),
           verify_ms: div(verify_us, 1000)
         }}
      else
        {_us, {:error, _} = err} -> err
        err -> err
      end
    end

    run(state, opts, flash, fn {:ok, _}, st -> %{st | mode: then} end)
  end

  def handle_call({:gpio, n, opts}, _from, state), do: run(state, opts, &Fast.gpio(&1, n))

  def handle_call({:set_gpio, n, level, opts}, _from, state), do: run(state, opts, &Fast.set_gpio(&1, n, level))

  def handle_call({:registers, opts}, _from, state),
    do: run(state, opts, &Fast.registers/1, fn {:ok, regs}, st -> %{st | mode: Fast.decode_mode(regs.input)} end)

  def handle_call({:card_info, opts}, _from, state),
    do: run(state, opts, &Fast.card_info/1, fn {:ok, _}, st -> %{st | mode: :host} end)

  def handle_call({:with_raw_disk, fun, opts}, _from, state) do
    raw = fn bot ->
      case Fast.mode(bot) do
        {:ok, :host} -> with {:ok, disk} <- Disk.open(bot, opts), do: fun.(disk)
        {:ok, other} -> {:error, {:not_in_host_mode, other}}
        err -> err
      end
    end

    {:reply, result, state} = run(state, opts, raw)
    {:reply, result, %{state | keep_detached: not Keyword.get(opts, :reattach, true)}}
  end

  def handle_call(:repair, _from, state) do
    state = refresh(%{state | keep_detached: false, kernel_driver: :unknown})

    case state.mux do
      nil ->
        {:reply, {:error, :not_connected}, state}

      mux ->
        state = repair_driver(state)
        {:reply, Sysfs.kernel_driver(mux), state}
    end
  end

  def handle_call({:subscribe, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | subscribers: Map.put(state.subscribers, ref, pid)}}
  end

  # ---- events ---------------------------------------------------------------

  @impl true
  def handle_info({:usb_hotplug, %{action: action}}, state) when action in [:add, :remove],
    do: {:noreply, refresh(state)}

  def handle_info({:usb_hotplug, _event}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, %{hotplug: pid} = state) do
    Logger.warning("usb_sd_mux: hotplug watcher exited (#{inspect(reason)}), checking sysfs on each call")
    {:noreply, %{state | hotplug: nil}}
  end

  # Device engines from sessions are linked to us. Their exits are handled
  # where the session runs, so the messages can be dropped.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, %{state | subscribers: Map.delete(state.subscribers, ref)}}

  @impl true
  def terminate(_reason, state) do
    state |> refresh() |> repair_driver()
    :ok
  catch
    _kind, _reason -> :ok
  end

  # ---- internals ------------------------------------------------------------

  defp maybe_verify(disk, source, opts) do
    if Keyword.get(opts, :verify, false), do: Disk.verify_stream(disk, source.(), 0), else: :ok
  end

  # Run `fun` in a session and update the cached mode from the result.
  defp run(state, opts, fun, on_ok \\ fn _result, st -> st end) do
    state = refresh(state)
    {result, state} = session(state, opts, fun)
    state = %{state | keep_detached: false}

    state =
      case result do
        :ok -> on_ok.(:ok, state)
        {:ok, _} = ok -> on_ok.(ok, state)
        {:error, :not_connected} -> state
        {:error, {:busy, _}} -> state
        {:error, _} -> %{state | mode: :unknown}
        _other -> state
      end

    state = if Keyword.get(opts, :reattach, true), do: repair_driver(state), else: state
    {:reply, result, state}
  end

  # Returns {result, state}; state remembers a device instance that passed
  # the model check and power-on fix-up, so later sessions skip both.
  defp session(%{mux: nil} = state, _opts, _fun), do: {{:error, :not_connected}, state}

  defp session(state, opts, fun) do
    with :ok <- check_idle(state, opts),
         {:ok, ref} <- device_ref(state) do
      known? = device_known?(state)

      result =
        BOT.with_session(ref, [reattach: Keyword.get(opts, :reattach, true), usb: state.usb], fn bot ->
          with :ok <- if(known?, do: :ok, else: check_device(bot)), do: {:checked, fun.(bot)}
        end)

      case result do
        {:checked, inner} -> {inner, %{state | device: %{key: device_key(state.mux), ref: ref}}}
        other -> {other, state}
      end
    else
      err -> {err, state}
    end
  catch
    # Includes exits from a device engine that died mid-session. The kernel
    # driver repair in run/4 covers the reattach that engine couldn't do.
    kind, reason -> {{:error, {kind, reason}}, state}
  end

  defp check_device(bot) do
    with :ok <- Fast.check_model(bot), do: Fast.assure_default_state(bot)
  end

  defp device_key(mux), do: {mux.busnum, mux.devnum, mux.sysfs_path}

  defp device_known?(%{device: %{key: key}, mux: mux}) when mux != nil, do: key == device_key(mux)
  defp device_known?(_state), do: false

  # With no card on the reader's side (DUT or off mode) nothing can be using
  # the disk, so the /proc scan is skipped. udev workers don't count: their
  # probing is read-only and udev redoes it after the next reprobe. Mounts and
  # holders refuse at once; other open file handles get a grace period
  # (open_grace, 3 s).
  defp check_idle(state, opts) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :open_grace, @open_grace_ms)
    check_idle_until(state, opts, deadline)
  end

  # Wall-clock deadline: each look scans /proc, which can itself take 100+ ms
  # on a busy desktop.
  defp check_idle_until(state, opts, deadline) do
    with false <- Keyword.get(opts, :force, false),
         {:ok, %{sectors: sectors} = block} when sectors > 0 <- Sysfs.block_device(state.mux),
         [_ | _] = users <- in_use(block, state.root) do
      if System.monotonic_time(:millisecond) < deadline and Enum.all?(users, &match?({:open, _, _, _}, &1)) do
        Process.sleep(@poll_ms)
        check_idle_until(state, opts, deadline)
      else
        {:error, {:busy, users}}
      end
    else
      _ -> :ok
    end
  end

  defp in_use(block, root), do: block |> Sysfs.users(root) |> Enum.reject(&Sysfs.udev_probe?/1)

  defp device_ref(state) do
    if device_known?(state) do
      {:ok, state.device.ref}
    else
      mux = state.mux

      case Enum.find(state.usb.list_devices(), &(&1.bus == mux.busnum and &1.address == mux.devnum)) do
        nil -> {:error, :not_connected}
        ref -> {:ok, ref}
      end
    end
  end

  # Put a kernel driver back on the card reader's interface if none is bound.
  defp repair_driver(%{mux: nil} = state), do: state
  defp repair_driver(%{keep_detached: true} = state), do: state
  defp repair_driver(%{kernel_driver: :absent} = state), do: state

  defp repair_driver(state) do
    # The mux may have gone away during the session that just ended.
    case refresh(state) do
      %{mux: nil} = state -> state
      state -> repair_present(state)
    end
  end

  defp repair_present(state) do
    case wait_unclaimed(state.mux, 10) do
      {:ok, "usbfs"} ->
        Logger.warning("usb_sd_mux #{state.serial}: another process holds the card reader through usbfs")
        state

      {:ok, _driver} ->
        state

      :none ->
        with :ok <- attach_kernel_driver(state) do
          case Sysfs.kernel_driver(state.mux) do
            {:ok, driver} ->
              Logger.warning("usb_sd_mux #{state.serial}: card reader had no kernel driver, reattached #{driver}")
              state

            # The attach worked but nothing bound: this kernel has no driver
            # for the reader. Stop trying until the mux reappears.
            :none ->
              Logger.info("usb_sd_mux #{state.serial}: no kernel driver binds to the card reader (no usb-storage?)")
              %{state | kernel_driver: :absent}
          end
        else
          error ->
            Logger.warning("usb_sd_mux #{state.serial}: could not reattach a kernel driver: #{inspect(error)}")
            state
        end
    end
  end

  # Our own sessions release their usbfs claim before this runs. A claim
  # still there may belong to a device engine that just died: the kernel
  # drops it when that engine's file descriptor closes. Give that a moment
  # before treating it as another process's claim.
  defp wait_unclaimed(mux, tries) do
    case Sysfs.kernel_driver(mux) do
      {:ok, "usbfs"} when tries > 0 ->
        Process.sleep(100)
        wait_unclaimed(mux, tries - 1)

      other ->
        other
    end
  end

  defp attach_kernel_driver(%{usb: usb} = state) do
    with {:ok, %{descriptor: {:ok, desc}} = ref} <- device_ref(state),
         {:ok, {iface, _ep_in, _ep_out}} <- BOT.find_interface(desc),
         {:ok, dev} <- usb.open(ref) do
      try do
        usb.attach_driver(dev, iface)
      after
        usb.close(dev)
      end
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Re-read sysfs. A different bus/device number means the mux was replugged,
  # so the cached mode no longer holds. Subscribers hear about transitions.
  defp refresh(state) do
    new = Sysfs.find_mux(state.serial, state.root)

    if same_device?(state.mux, new) do
      %{state | mux: new}
    else
      if state.mux, do: notify(state, :disconnected)
      if new, do: notify(state, :connected)
      %{state | mux: new, mode: :unknown, kernel_driver: :unknown, device: nil}
    end
  end

  defp same_device?(nil, nil), do: true

  defp same_device?(%Sysfs.Mux{busnum: b, devnum: d, sysfs_path: p}, %Sysfs.Mux{busnum: b, devnum: d, sysfs_path: p}),
    do: true

  defp same_device?(_old, _new), do: false

  defp notify(state, event) do
    for {_ref, pid} <- state.subscribers, do: send(pid, {:usb_sd_mux, state.serial, event})
  end

  defp status(state) do
    %{
      serial: state.serial,
      connected: state.mux != nil,
      mode: state.mode,
      mux: state.mux,
      kernel_driver: state.mux && Sysfs.kernel_driver(state.mux),
      block_device: state.mux && Sysfs.block_device(state.mux),
      hotplug: state.hotplug != nil,
      root: state.root
    }
  end
end
