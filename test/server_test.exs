defmodule UsbSdMux.ServerTest do
  # The fake device is found through application env, so these run serially.
  use ExUnit.Case, async: false

  alias UsbSdMux.{Disk, FakeSysfs, FakeUSB}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @serial "00048.01463"

  setup %{tmp_dir: root} = context do
    tree = FakeSysfs.build(root, partitions: 2)
    fake = FakeUSB.start(Keyword.merge([sysfs_iface: tree.iface], context[:fake] || []))
    Application.put_env(:usb_sd_mux, :fake_usb, {fake, 1, 3})
    on_exit(fn -> Application.delete_env(:usb_sd_mux, :fake_usb) end)
    %{root: root, tree: tree, fake: fake}
  end

  defp start_mux(root) do
    start_supervised!({UsbSdMux, serial: @serial, root: root, usb: FakeUSB, hotplug: false})
  end

  defp opens(fake), do: Enum.count(FakeUSB.calls(fake), &(&1 == :open))

  test "mode is read from the hardware once, then answered from the cache", %{root: root, fake: fake} do
    start_mux(root)
    assert {:ok, :dut} = UsbSdMux.mode(@serial)
    assert opens(fake) == 1
    assert {:ok, :dut} = UsbSdMux.mode(@serial)
    assert opens(fake) == 1
    assert {:ok, :dut} = UsbSdMux.mode(@serial, refresh: true)
    assert opens(fake) == 2
  end

  test "switch updates the cache; await_card finds the block device", %{root: root, tree: tree, fake: fake} do
    start_mux(root)
    # Mode unknown and no media yet: keeps polling until the timeout.
    assert {:error, :timeout} = UsbSdMux.await_card(@serial, 0)
    assert :ok = UsbSdMux.switch(@serial, :host)
    sessions = opens(fake)
    assert {:ok, :host} = UsbSdMux.mode(@serial)
    assert opens(fake) == sessions

    assert {:error, :timeout} = UsbSdMux.await_card(@serial, 200)
    FakeSysfs.set_sectors(tree, 2048)
    assert {:ok, "/dev/sda"} = UsbSdMux.await_card(@serial, 1000)

    assert :ok = UsbSdMux.switch(@serial, :dut)
    assert {:error, {:not_in_host_mode, :dut}} = UsbSdMux.await_card(@serial, 1000)
  end

  test "a mounted partition blocks every session unless forced", %{root: root, tree: tree, fake: fake} do
    start_mux(root)
    FakeSysfs.set_sectors(tree, 2048)
    FakeSysfs.mount(root, "8:1", "/mnt/boot")
    opened = opens(fake)

    assert {:error, {:busy, [{:mounted, "/dev/sda1", "/mnt/boot"}]}} = UsbSdMux.switch(@serial, :host)
    assert {:error, {:busy, _}} = UsbSdMux.mode(@serial)
    assert {:error, {:busy, _}} = UsbSdMux.gpio(@serial, 0)
    assert opens(fake) == opened

    assert :ok = UsbSdMux.switch(@serial, :host, force: true)
    FakeSysfs.unmount_all(root)
    assert {:ok, :host} = UsbSdMux.mode(@serial, refresh: true)
  end

  test "an open file handle that stays open blocks after the grace period", %{root: root, tree: tree} do
    start_mux(root)
    FakeSysfs.set_sectors(tree, 2048)
    FakeSysfs.open_fd(root, 999, 5, "/dev/sda", "dd")
    {us, result} = :timer.tc(fn -> UsbSdMux.switch(@serial, :host, open_grace: 300) end)
    assert {:error, {:busy, [{:open, 999, "dd", "/dev/sda"}]}} = result
    assert us >= 300_000
    # The grace is wall-clock time, not the sum of the sleeps between scans.
    assert us < 1_000_000
  end

  test "a short-lived opener is waited out", %{root: root, tree: tree} do
    start_mux(root)
    FakeSysfs.set_sectors(tree, 2048)
    FakeSysfs.open_fd(root, 999, 5, "/dev/sda1", "blkid")

    spawn(fn ->
      Process.sleep(300)
      FakeSysfs.close_fd(root, 999, 5)
    end)

    assert :ok = UsbSdMux.switch(@serial, :host)
  end

  test "udev workers probing the disk don't block a session", %{root: root, tree: tree} do
    start_mux(root)
    FakeSysfs.set_sectors(tree, 2048)
    FakeSysfs.open_fd(root, 321, 4, "/dev/sda2", "(udev-worker)")
    {us, result} = :timer.tc(fn -> UsbSdMux.switch(@serial, :host, open_grace: 5000) end)
    assert result == :ok
    assert us < 5_000_000
  end

  test "with no card on the reader's side, open handles don't matter", %{root: root} do
    start_mux(root)
    FakeSysfs.open_fd(root, 999, 5, "/dev/sda", "dd")
    assert :ok = UsbSdMux.switch(@serial, :host, open_grace: 5000)
  end

  test "await_card waits for udev's queue and database", %{root: root, tree: tree} do
    start_mux(root)
    :ok = UsbSdMux.switch(@serial, :host)
    FakeSysfs.set_sectors(tree, 2048)
    FakeSysfs.udev(root, queue: true)
    assert {:error, :timeout} = UsbSdMux.await_card(@serial, 200)
    # Kernel done is enough without waiting for udev.
    assert {:ok, "/dev/sda"} = UsbSdMux.await_card(@serial, timeout: 200, udev: false)
    # Queue empty but the disk not in udev's database yet: still waiting.
    FakeSysfs.udev(root, queue: false)
    assert {:error, :timeout} = UsbSdMux.await_card(@serial, 200)
    FakeSysfs.udev(root, queue: false, devices: ["8:0"])
    assert {:ok, "/dev/sda"} = UsbSdMux.await_card(@serial, 200)
  end

  test "the model check and power-on fix-up run once per device instance", %{root: root, fake: fake} do
    start_mux(root)
    inquiries = fn -> Enum.count(FakeUSB.calls(fake), &match?({:bulk_in, 0x82, 36}, &1)) end

    for _ <- 1..3, do: {:ok, _} = UsbSdMux.mode(@serial, refresh: true)
    assert inquiries.() == 1

    FakeSysfs.build(root, devnum: 9)
    Application.put_env(:usb_sd_mux, :fake_usb, {fake, 1, 9})
    {:ok, _} = UsbSdMux.mode(@serial, refresh: true)
    assert inquiries.() == 2
  end

  test "a switch reads the expander once", %{root: root, fake: fake} do
    start_mux(root)
    {:ok, _} = UsbSdMux.mode(@serial)
    reads = fn -> Enum.count(FakeUSB.calls(fake), &match?({:bulk_in, 0x82, 512}, &1)) end
    before = reads.()
    :ok = UsbSdMux.switch(@serial, :dut, power_down_ms: 0)
    assert reads.() - before == 1
  end

  test "flash: one session from DUT to written card and back to DUT", %{root: root, fake: fake} do
    start_mux(root)
    image = [:binary.copy(<<7>>, 512 * 300), "tail"]
    sessions = opens(fake)

    assert {:ok, %{blocks: 301, bytes: 154_112}} = UsbSdMux.flash(@serial, image, verify: true, power_down_ms: 0)
    assert opens(fake) == sessions + 1
    assert {:ok, :dut} = UsbSdMux.mode(@serial)
    assert FakeUSB.block(fake, 299) == :binary.copy(<<7>>, 512)
    assert FakeUSB.block(fake, 300) == "tail" <> :binary.copy(<<0>>, 508)
    assert FakeUSB.block(fake, 301) == FakeUSB.pattern(301)
  end

  test "flash from a file path, ending in host mode", %{root: root, tmp_dir: tmp_dir, fake: fake} do
    start_mux(root)
    path = Path.join(tmp_dir, "image.img")
    File.write!(path, :crypto.strong_rand_bytes(512 * 10))
    assert {:ok, %{blocks: 10}} = UsbSdMux.flash(@serial, path, then: :host, power_down_ms: 0)
    assert {:ok, :host} = UsbSdMux.mode(@serial)
    assert IO.iodata_to_binary(for lba <- 0..9, do: FakeUSB.block(fake, lba)) == File.read!(path)
  end

  @tag fake: [driver: nil]
  test "a card reader left without a kernel driver is repaired at start", %{root: root, fake: fake} do
    assert FakeUSB.driver(fake) == nil
    start_mux(root)
    assert FakeUSB.driver(fake) == "usb-storage"
    assert %{kernel_driver: {:ok, "usb-storage"}} = UsbSdMux.status(@serial)
  end

  test "a device engine dying mid-session: error returned, driver repaired, process alive",
       %{root: root, fake: fake} do
    pid = start_mux(root)
    {:ok, :dut} = UsbSdMux.mode(@serial)
    FakeUSB.inject(fake, :engine_dies)

    assert {:error, {:exit, {:noproc, _}}} = UsbSdMux.switch(@serial, :host)
    assert Process.alive?(pid)
    assert FakeUSB.driver(fake) == "usb-storage"
    assert %{mode: :unknown} = UsbSdMux.status(@serial)
    assert {:ok, _} = UsbSdMux.mode(@serial)
  end

  test "an exception inside a raw-disk function is returned, not fatal", %{root: root, fake: fake} do
    pid = start_mux(root)
    :ok = UsbSdMux.switch(@serial, :host)

    assert {:error, {:error, %RuntimeError{message: "boom"}}} =
             UsbSdMux.with_raw_disk(@serial, fn _disk -> raise "boom" end)

    assert Process.alive?(pid)
    assert FakeUSB.driver(fake) == "usb-storage"
  end

  test "raw disk access needs host mode", %{root: root} do
    start_mux(root)
    assert {:error, {:not_in_host_mode, :dut}} = UsbSdMux.with_raw_disk(@serial, fn _ -> :never end)
  end

  test "reattach: false keeps the kernel off until the next operation", %{root: root, fake: fake} do
    start_mux(root)
    :ok = UsbSdMux.switch(@serial, :host)
    block = FakeUSB.pattern(7)

    assert {:ok, ^block} = UsbSdMux.with_raw_disk(@serial, &Disk.read(&1, 7, 1), reattach: false)
    assert FakeUSB.driver(fake) == nil
    assert %{kernel_driver: :none} = UsbSdMux.status(@serial)

    assert {:ok, :host} = UsbSdMux.mode(@serial, refresh: true)
    assert FakeUSB.driver(fake) == "usb-storage"
  end

  @tag fake: [driver: nil, kernel_has_storage: false]
  test "a kernel without usb-storage: control and raw disk still work", %{root: root, fake: fake} do
    start_mux(root)
    assert FakeUSB.driver(fake) == nil
    assert :ok = UsbSdMux.switch(@serial, :host)
    payload = :binary.copy(<<0xA5>>, 1024)
    assert :ok = UsbSdMux.with_raw_disk(@serial, &Disk.write(&1, 10, payload))
    assert {:ok, ^payload} = UsbSdMux.with_raw_disk(@serial, &Disk.read(&1, 10, 2))
    assert UsbSdMux.repair(@serial) == :none
  end

  test "unplug and replug: subscribers hear it, the cached mode is dropped", %{root: root, tree: tree, fake: fake} do
    pid = start_mux(root)
    :ok = UsbSdMux.subscribe(@serial)
    :ok = UsbSdMux.switch(@serial, :host)

    File.rm_rf!(tree.dev)
    send(pid, {:usb_hotplug, %{action: :remove, busnum: 1, devnum: 3}})
    assert_receive {:usb_sd_mux, @serial, :disconnected}
    assert {:error, :not_connected} = UsbSdMux.switch(@serial, :dut)
    assert %{connected: false} = UsbSdMux.status(@serial)

    FakeSysfs.build(root, devnum: 5)
    Application.put_env(:usb_sd_mux, :fake_usb, {fake, 1, 5})
    send(pid, {:usb_hotplug, %{action: :add, busnum: 1, devnum: 5}})
    assert_receive {:usb_sd_mux, @serial, :connected}
    assert %{connected: true, mode: :unknown, mux: %{devnum: 5}} = UsbSdMux.status(@serial)
    assert {:ok, :host} = UsbSdMux.mode(@serial)
  end

  test "the mux vanishing mid-session isn't mistaken for a kernel without a driver",
       %{root: root, tree: tree, fake: fake} do
    start_mux(root)
    :ok = UsbSdMux.subscribe(@serial)
    :ok = UsbSdMux.switch(@serial, :host)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        UsbSdMux.with_raw_disk(@serial, fn _disk ->
          FakeUSB.unplug(fake)
          File.rm_rf!(tree.dev)
          Application.delete_env(:usb_sd_mux, :fake_usb)
          :unplugged
        end)
      end)

    refute log =~ "no kernel driver binds"
    assert_receive {:usb_sd_mux, @serial, :disconnected}
    assert %{connected: false, mode: :unknown} = UsbSdMux.status(@serial)
  end

  test "a replug is noticed on the next call even without hotplug events", %{root: root, fake: fake} do
    start_mux(root)
    :ok = UsbSdMux.switch(@serial, :host)
    FakeSysfs.build(root, devnum: 6)
    Application.put_env(:usb_sd_mux, :fake_usb, {fake, 1, 6})
    assert %{mode: :unknown, mux: %{devnum: 6}} = UsbSdMux.status(@serial)
  end

  test "list/1 reads sysfs only", %{root: root, fake: fake} do
    assert [%{serial: @serial}] = UsbSdMux.list(root)
    assert FakeUSB.calls(fake) == []
  end
end
