defmodule UsbSdMux.FakeSysfs do
  @moduledoc false
  # Builds the slice of /sys and /proc that UsbSdMux.Sysfs reads, under a
  # temporary root, shaped like a real FAST attached at 1-1 (bus 1, device 3).

  def build(root, opts \\ []) do
    devices = Path.join(root, "sys/bus/usb/devices")
    dev = Path.join(devices, Keyword.get(opts, :port, "1-1"))

    attrs(dev, %{
      "idVendor" => "0424",
      "idProduct" => "4041",
      "manufacturer" => "Linux Automation GmbH",
      "product" => "usb-sd-mux FAST",
      "serial" => Keyword.get(opts, :serial, "00048.01463"),
      "busnum" => "#{Keyword.get(opts, :busnum, 1)}",
      "devnum" => "#{Keyword.get(opts, :devnum, 3)}"
    })

    iface = Path.join(dev, Path.basename(dev) <> ":1.0")
    File.mkdir_p!(iface)
    # Real sysfs also lists interfaces at the top level; list_muxes must skip them.
    attrs(Path.join(devices, Path.basename(iface)), %{"bInterfaceClass" => "08"})

    block = Path.join(iface, "host6/target6:0:0/6:0:0:0/block/sda")
    attrs(block, %{"dev" => "8:0", "size" => "#{Keyword.get(opts, :sectors, 0)}"})
    File.mkdir_p!(Path.join(block, "holders"))

    for i <- 1..Keyword.get(opts, :partitions, 0)//1 do
      part = Path.join(block, "sda#{i}")
      attrs(part, %{"dev" => "8:#{i}", "partition" => "#{i}"})
      File.mkdir_p!(Path.join(part, "holders"))
    end

    # Same Microchip IDs, not a mux; and a root hub.
    attrs(Path.join(devices, "1-2"), %{
      "idVendor" => "0424",
      "idProduct" => "4041",
      "manufacturer" => "Some Card Reader Co",
      "product" => "Card Reader",
      "serial" => "XYZ",
      "busnum" => "1",
      "devnum" => "4"
    })

    attrs(Path.join(devices, "usb1"), %{"idVendor" => "1d6b", "idProduct" => "0002", "busnum" => "1", "devnum" => "1"})

    File.mkdir_p!(Path.join(root, "proc/self"))
    File.write!(mountinfo(root), "22 1 0:21 / /proc rw,nosuid - proc proc rw\n")

    %{root: root, dev: dev, iface: iface, block: block}
  end

  def mount(root, dev, mountpoint),
    do: File.write!(mountinfo(root), "99 1 #{dev} / #{mountpoint} rw,relatime - vfat /dev/x rw\n", [:append])

  def unmount_all(root), do: File.write!(mountinfo(root), "22 1 0:21 / /proc rw,nosuid - proc proc rw\n")

  def open_fd(root, pid, fd, target, comm \\ nil) do
    dir = Path.join(root, "proc/#{pid}/fd")
    File.mkdir_p!(dir)
    if comm, do: File.write!(Path.join(root, "proc/#{pid}/comm"), comm <> "\n")
    File.ln_s!(target, Path.join(dir, "#{fd}"))
  end

  def close_fd(root, pid, fd), do: File.rm!(Path.join(root, "proc/#{pid}/fd/#{fd}"))

  def set_sectors(%{block: block}, sectors), do: File.write!(Path.join(block, "size"), "#{sectors}\n")

  # udev's runtime state: the event queue marker and device database records.
  def udev(root, opts) do
    dir = Path.join(root, "run/udev")
    File.mkdir_p!(Path.join(dir, "data"))
    queue = Path.join(dir, "queue")
    if Keyword.fetch!(opts, :queue), do: File.write!(queue, ""), else: File.rm(queue)
    for dev <- Keyword.get(opts, :devices, []), do: File.write!(Path.join(dir, "data/b" <> dev), "")
    :ok
  end

  defp mountinfo(root), do: Path.join(root, "proc/self/mountinfo")

  defp attrs(dir, map) do
    File.mkdir_p!(dir)
    for {k, v} <- map, do: File.write!(Path.join(dir, k), v <> "\n")
  end
end
