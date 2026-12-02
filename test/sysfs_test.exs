defmodule UsbSdMux.SysfsTest do
  use ExUnit.Case, async: true

  alias UsbSdMux.{FakeSysfs, Sysfs}

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    %{tree: FakeSysfs.build(root, sectors: 15_523_840, partitions: 3), root: root}
  end

  test "finds the mux and skips other devices, root hubs and interfaces", %{root: root, tree: tree} do
    assert [%Sysfs.Mux{serial: "00048.01463", busnum: 1, devnum: 3, product: "usb-sd-mux FAST"} = mux] =
             Sysfs.list_muxes(root)

    assert mux.sysfs_path == tree.dev
    assert Sysfs.find_mux("00048.01463", root) == mux
    assert Sysfs.find_mux("nope", root) == nil
  end

  test "kernel driver binding", %{root: root, tree: tree} do
    mux = Sysfs.find_mux("00048.01463", root)
    assert Sysfs.kernel_driver(mux) == :none
    File.ln_s!("../../../bus/usb/drivers/usb-storage", Path.join(tree.iface, "driver"))
    assert Sysfs.kernel_driver(mux) == {:ok, "usb-storage"}
  end

  test "block device and partitions", %{root: root} do
    mux = Sysfs.find_mux("00048.01463", root)

    assert {:ok, %{name: "sda", path: "/dev/sda", dev: "8:0", sectors: 15_523_840, partitions: parts}} =
             Sysfs.block_device(mux)

    assert Enum.map(parts, &{&1.path, &1.dev}) == [{"/dev/sda1", "8:1"}, {"/dev/sda2", "8:2"}, {"/dev/sda3", "8:3"}]
  end

  test "no block device before usb-storage has probed", %{tmp_dir: root} do
    tree = FakeSysfs.build(Path.join(root, "other"))
    File.rm_rf!(Path.join(tree.iface, "host6"))
    assert Sysfs.block_device(Sysfs.find_mux("00048.01463", Path.join(root, "other"))) == :none
  end

  describe "users" do
    setup %{root: root} do
      {:ok, block} = Sysfs.block_device(Sysfs.find_mux("00048.01463", root))
      %{block: block}
    end

    test "nothing", %{root: root, block: block} do
      assert Sysfs.users(block, root) == []
    end

    test "mounted partition, by device number, with an escaped mountpoint", %{root: root, block: block} do
      FakeSysfs.mount(root, "8:2", "/media/my\\040card")
      FakeSysfs.mount(root, "8:17", "/elsewhere")
      assert Sysfs.users(block, root) == [{:mounted, "/dev/sda2", "/media/my card"}]
    end

    test "open file handles on the disk or a partition", %{root: root, block: block} do
      FakeSysfs.open_fd(root, 4242, 3, "/dev/sda", "(udev-worker)")
      FakeSysfs.open_fd(root, 4242, 4, "/dev/sdb")
      FakeSysfs.open_fd(root, 77, 9, "/dev/sda3")

      assert Enum.sort(Sysfs.users(block, root)) == [
               {:open, 77, nil, "/dev/sda3"},
               {:open, 4242, "(udev-worker)", "/dev/sda"}
             ]
    end

    test "udev workers are recognised" do
      assert Sysfs.udev_probe?({:open, 1, "(udev-worker)", "/dev/sda"})
      assert Sysfs.udev_probe?({:open, 1, "systemd-udevd", "/dev/sda1"})
      refute Sysfs.udev_probe?({:open, 1, "dd", "/dev/sda"})
      refute Sysfs.udev_probe?({:mounted, "/dev/sda1", "/mnt"})
    end

    test "udev settled: no udev at all, queue, database record", %{root: root, block: block} do
      assert Sysfs.udev_settled?(block, root)
      FakeSysfs.udev(root, queue: true, devices: ["8:0"])
      refute Sysfs.udev_settled?(block, root)
      FakeSysfs.udev(root, queue: false)
      assert Sysfs.udev_settled?(block, root)
      File.rm!(Path.join(root, "run/udev/data/b8:0"))
      refute Sysfs.udev_settled?(block, root)
    end

    test "holders such as device-mapper", %{root: root, tree: tree, block: block} do
      File.mkdir_p!(Path.join(tree.block, "sda1/holders/dm-0"))
      assert Sysfs.users(block, root) == [{:holder, "/dev/sda1", "dm-0"}]
    end
  end
end
