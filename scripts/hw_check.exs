# End-to-end check against a real USB-SD-Mux FAST. Run as root.
#
#   mix run scripts/hw_check.exs <usb serial> [usbip-host usbip-busid]
#
# OVERWRITES PARTS OF THE CARD (blocks 1_000_000.. and 2_000_000..; the flash
# section rewrites the first 6 MiB and then restores it).
# With the usbip arguments, the unplug section unplugs and replugs the mux
# over USB/IP. HW_ONLY=basics,busy,raw,flash,crash,unplug picks sections (default
# all). Stops at the first failed check and always returns the mux to DUT.

alias UsbSdMux.Disk

defmodule HW do
  def step(label, fun) do
    {us, result} = :timer.tc(fun)
    shown = inspect(result, binaries: :as_strings, limit: 6, printable_limit: 60)
    IO.puts("  #{String.pad_trailing(label, 36)} #{shown}  (#{ms(us)} ms)")
    result
  end

  def check(label, true), do: IO.puts("  ok #{label}")
  def check(label, other), do: raise("FAILED: #{label}: #{inspect(other)}")

  def section(title), do: IO.puts("\n== #{title}")
  def ms(us), do: div(us, 1000)
  def mbps(bytes, us), do: Float.round(bytes / us, 1)

  def wait_until(label, timeout_ms, fun) do
    started = System.monotonic_time(:millisecond)
    wait_loop(label, started, started + timeout_ms, fun)
  end

  defp wait_loop(label, started, deadline, fun) do
    now = System.monotonic_time(:millisecond)

    cond do
      fun.() -> IO.puts("  ok #{label} (#{now - started} ms)")
      now >= deadline -> raise("FAILED: timed out waiting for #{label}")
      true -> Process.sleep(100) && wait_loop(label, started, deadline, fun)
    end
  end

  def await_message(label, message, timeout) do
    receive do
      ^message -> IO.puts("  ok #{label}")
    after
      timeout -> raise "FAILED: #{label}: nothing within #{timeout} ms"
    end
  end

  # Host mode with the card settled; returns the disk's path.
  def host!(serial) do
    :ok = UsbSdMux.switch(serial, :host)
    {:ok, dev} = UsbSdMux.await_card(serial)
    dev
  end

  # Read through the kernel's block device, bypassing the page cache.
  def kernel_read(path, lba, count) do
    {out, 0} =
      System.cmd("dd", [
        "if=#{path}",
        "bs=1M",
        "skip=#{lba * 512}",
        "count=#{count * 512}",
        "iflag=direct,skip_bytes,count_bytes",
        "status=none"
      ])

    out
  end

  def usbip(:detach, {_host, busid}) do
    {ports, 0} = System.cmd("usbip", ["port"])

    # "Port 00: <Port in Use> ..." followed by lines naming the remote busid.
    {_, port} =
      ports
      |> String.split("\n")
      |> Enum.reduce({nil, nil}, fn line, {current, found} ->
        current =
          case Regex.run(~r/^Port (\d+):/, line) do
            [_, n] -> String.to_integer(n)
            nil -> current
          end

        {current, found || if(String.contains?(line, "/#{busid}"), do: current)}
      end)

    {_, 0} = System.cmd("usbip", ["detach", "-p", "#{port}"])
  end

  def usbip(:attach, {host, busid}), do: {_, 0} = System.cmd("usbip", ["attach", "-r", host, "-b", busid])

  def basics(serial) do
    section("basics")
    IO.puts("  muxes: #{inspect(Enum.map(UsbSdMux.list(), & &1.serial))}")
    status = step("status", fn -> UsbSdMux.status(serial) end)

    check(
      "connected, hotplug events, usb-storage bound",
      match?(%{connected: true, hotplug: true, kernel_driver: {:ok, "usb-storage"}}, status)
    )

    {:ok, mode} = step("mode (hardware read)", fn -> UsbSdMux.mode(serial) end)
    {us, {:ok, ^mode}} = :timer.tc(fn -> UsbSdMux.mode(serial) end)
    check("second mode/1 answered from cache (#{ms(us)} ms)", us < 20_000)
    step("registers", fn -> UsbSdMux.registers(serial) end)
    check("switch :off", step("switch :off", fn -> UsbSdMux.switch(serial, :off) end) == :ok)
    check("switch :host", step("switch :host", fn -> UsbSdMux.switch(serial, :host) end) == :ok)
    step("await_card", fn -> UsbSdMux.await_card(serial) end)
    {:ok, info} = step("card_info", fn -> UsbSdMux.card_info(serial) end)
    check("CID is the SanDisk SA08G", info.cid.product_name == "SA08G")

    for n <- [0, 1] do
      check("gpio #{n} low", UsbSdMux.set_gpio(serial, n, :low) == :ok and UsbSdMux.gpio(serial, n) == {:ok, :low})
      check("gpio #{n} high", UsbSdMux.set_gpio(serial, n, :high) == :ok and UsbSdMux.gpio(serial, n) == {:ok, :high})
    end
  end

  def busy(serial, mnt) do
    section("busy check")
    dev = host!(serial)
    %{block_device: {:ok, block}} = UsbSdMux.status(serial)
    [first | _] = block.partitions
    File.mkdir_p!(mnt)
    {_, 0} = System.cmd("mount", ["-o", "ro", first.path, mnt])
    result = step("switch :dut while #{first.path} is mounted", fn -> UsbSdMux.switch(serial, :dut) end)
    check("refused as busy", match?({:error, {:busy, [{:mounted, _, ^mnt}]}}, result))
    check("mode still answered (cache)", UsbSdMux.mode(serial) == {:ok, :host})
    check("block device untouched", match?(%{block_device: {:ok, %{name: _}}}, UsbSdMux.status(serial)))
    {_, 0} = System.cmd("umount", [mnt])

    # Erlang's :spawn already runs the command through `sh -c exec ...`.
    holder = Port.open({:spawn, "sleep 60 < #{dev}"}, [:binary])
    {:os_pid, os_pid} = Port.info(holder, :os_pid)
    Process.sleep(200)
    result = step("switch :dut while #{dev} is open", fn -> UsbSdMux.switch(serial, :dut) end)
    check("refused as busy (pid #{os_pid})", match?({:error, {:busy, [{:open, ^os_pid, "sleep", ^dev}]}}, result))
    System.cmd("kill", ["#{os_pid}"])
    Process.sleep(200)
  end

  def raw(serial) do
    section("raw disk (kernel block device as the reference)")
    host!(serial)
    kernel_sectors = UsbSdMux.status(serial).block_device |> elem(1) |> Map.fetch!(:sectors)
    n = 32_768

    {us, {:ok, {capacity, raw}}} =
      :timer.tc(fn ->
        UsbSdMux.with_raw_disk(serial, fn disk ->
          with {:ok, data} <- Disk.read(disk, 0, n), do: {:ok, {disk.block_count, data}}
        end)
      end)

    IO.puts("  raw read 16 MiB from block 0: #{mbps(byte_size(raw), us)} MB/s (session incl.)")
    check("READ CAPACITY matches the kernel (#{capacity} blocks)", capacity == kernel_sectors)
    {:ok, dev} = UsbSdMux.await_card(serial)
    {kus, kernel} = :timer.tc(fn -> kernel_read(dev, 0, n) end)
    IO.puts("  kernel read 16 MiB from block 0: #{mbps(byte_size(kernel), kus)} MB/s")
    check("raw read == kernel read (16 MiB)", raw == kernel)

    pattern = :crypto.strong_rand_bytes(8 * 1024 * 1024)
    blocks = div(byte_size(pattern), 512)

    {us, result} =
      :timer.tc(fn ->
        UsbSdMux.with_raw_disk(serial, fn disk ->
          with :ok <- Disk.write(disk, 1_000_000, pattern), do: Disk.read(disk, 1_000_000, blocks)
        end)
      end)

    check("raw write 8 MiB at block 1_000_000 reads back raw (#{ms(us)} ms incl. read)", result == {:ok, pattern})
    {:ok, dev} = UsbSdMux.await_card(serial)
    check("kernel reads the same 8 MiB", kernel_read(dev, 1_000_000, blocks) == pattern)

    image = Path.join(System.tmp_dir!(), "usb_sd_mux_hw_image.bin")
    File.write!(image, :crypto.strong_rand_bytes(3 * 1024 * 1024 + 100))
    size = File.stat!(image).size

    {us, {:ok, written}} =
      :timer.tc(fn ->
        UsbSdMux.with_raw_disk(serial, &Disk.write_stream(&1, File.stream!(image, 122_880), 2_000_000))
      end)

    IO.puts("  write_stream #{size} bytes: #{written} blocks, #{mbps(size, us)} MB/s (session incl.)")
    {:ok, dev} = UsbSdMux.await_card(serial)
    padded = File.read!(image) <> :binary.copy(<<0>>, written * 512 - size)
    check("kernel reads the streamed file, zero-padded", kernel_read(dev, 2_000_000, written) == padded)
    File.rm!(image)

    {:ok, _} = UsbSdMux.with_raw_disk(serial, &Disk.read(&1, 0, 1), reattach: false)

    check(
      "reattach: false leaves no kernel driver",
      match?(%{kernel_driver: :none, block_device: :none}, UsbSdMux.status(serial))
    )

    check(
      "next operation puts it back",
      UsbSdMux.mode(serial, refresh: true) == {:ok, :host} and
        UsbSdMux.status(serial).kernel_driver == {:ok, "usb-storage"}
    )
  end

  def flash(serial) do
    section("flash: one session, DUT -> host -> write -> DUT (kernel as the reference)")
    host!(serial)
    {:ok, original} = UsbSdMux.with_raw_disk(serial, &Disk.read(&1, 0, 12_288))
    :ok = UsbSdMux.switch(serial, :dut)
    image = Path.join(System.tmp_dir!(), "usb_sd_mux_hw_flash.img")
    File.write!(image, :crypto.strong_rand_bytes(6 * 1024 * 1024 - 300))

    {:ok, result} = step("flash 6 MiB, verify: true", fn -> UsbSdMux.flash(serial, image, verify: true) end)
    check("mode is :dut afterwards (cached)", UsbSdMux.mode(serial) == {:ok, :dut})
    dev = host!(serial)
    padded = File.read!(image) <> :binary.copy(<<0>>, result.blocks * 512 - File.stat!(image).size)
    check("kernel reads the flashed image from block 0", kernel_read(dev, 0, result.blocks) == padded)
    File.rm!(image)

    :ok = UsbSdMux.switch(serial, :dut)
    {:ok, _} = step("flash the original 6 MiB back", fn -> UsbSdMux.flash(serial, [original], verify: true) end)
    dev = host!(serial)
    check("partition table restored", match?(%{block_device: {:ok, %{partitions: [_ | _]}}}, UsbSdMux.status(serial)))
    check("kernel reads the original bytes", kernel_read(dev, 0, 12_288) == original)
  end

  def crash(serial) do
    section("crash: mux process killed mid-switch")
    [{old, _}] = Registry.lookup(UsbSdMux.Registry, serial)

    task =
      Task.async(fn ->
        try do
          UsbSdMux.switch(serial, :dut)
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    Process.sleep(500)
    Process.exit(old, :kill)
    Task.await(task)
    mux = Enum.find(UsbSdMux.list(), &(&1.serial == serial))
    IO.puts("  right after the kill, the reader's driver: #{inspect(UsbSdMux.Sysfs.kernel_driver(mux))}")

    wait_until("supervisor restarted the mux process", 5000, fn ->
      match?([{pid, _}] when pid != old, Registry.lookup(UsbSdMux.Registry, serial))
    end)

    check("restart repaired the kernel driver", UsbSdMux.status(serial).kernel_driver == {:ok, "usb-storage"})
    step("mode after the interrupted switch", fn -> UsbSdMux.mode(serial) end)
  end

  def unplug(serial, usbip) do
    section("unplug (USB/IP detach) and replug, idle")
    :ok = UsbSdMux.subscribe(serial)
    usbip(:detach, usbip)
    await_message(":disconnected notification", {:usb_sd_mux, serial, :disconnected}, 5000)
    check("operations report not_connected", UsbSdMux.switch(serial, :host) == {:error, :not_connected})
    usbip(:attach, usbip)
    await_message(":connected notification", {:usb_sd_mux, serial, :connected}, 15_000)

    wait_until("usb-storage bound after replug", 10_000, fn ->
      UsbSdMux.status(serial).kernel_driver == {:ok, "usb-storage"}
    end)

    step("mode after replug (cache dropped, hardware read)", fn -> UsbSdMux.mode(serial) end)

    section("unplug in the middle of a switch")
    task = Task.async(fn -> UsbSdMux.switch(serial, :host) end)
    Process.sleep(400)
    usbip(:detach, usbip)
    result = step("switch :host interrupted by unplug", fn -> Task.await(task, 30_000) end)
    alive = Process.alive?(GenServer.whereis(UsbSdMux.Server.via(serial)))
    check("returned an error, mux process alive", match?({:error, _}, result) and alive)
    await_message(":disconnected notification", {:usb_sd_mux, serial, :disconnected}, 5000)
    usbip(:attach, usbip)
    await_message(":connected notification", {:usb_sd_mux, serial, :connected}, 15_000)

    wait_until("usb-storage bound after replug", 10_000, fn ->
      UsbSdMux.status(serial).kernel_driver == {:ok, "usb-storage"}
    end)

    step("mode after the interrupted switch", fn -> UsbSdMux.mode(serial) end)
  end
end

{serial, usbip} =
  case System.argv() do
    [serial] -> {serial, nil}
    [serial, host, busid] -> {serial, {host, busid}}
  end

sections = "HW_ONLY" |> System.get_env("basics,busy,raw,flash,crash,unplug") |> String.split(",")
mnt = Path.join(System.tmp_dir!(), "usb_sd_mux_hw_mnt")

{:ok, sup} =
  Supervisor.start_link([{UsbSdMux, serial: serial}], strategy: :one_for_one, max_restarts: 10, max_seconds: 60)

try do
  if "basics" in sections, do: HW.basics(serial)
  if "busy" in sections, do: HW.busy(serial, mnt)
  if "raw" in sections, do: HW.raw(serial)
  if "flash" in sections, do: HW.flash(serial)
  if "crash" in sections, do: HW.crash(serial)
  if "unplug" in sections and usbip, do: HW.unplug(serial, usbip)
after
  HW.section("cleanup")
  System.cmd("umount", [mnt], stderr_to_stdout: true)

  HW.step("switch :dut", fn ->
    UsbSdMux.set_gpio(serial, 0, :high, force: true)
    UsbSdMux.set_gpio(serial, 1, :high, force: true)
    UsbSdMux.switch(serial, :dut, force: true)
  end)

  HW.step("mode (hardware read)", fn -> UsbSdMux.mode(serial, refresh: true) end)
  HW.step("registers", fn -> UsbSdMux.registers(serial) end)
  Supervisor.stop(sup)
end
