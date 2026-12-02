defmodule UsbSdMux.Sysfs do
  @moduledoc """
  Find muxes, their card's block device, and whatever is using that block
  device, by reading `/sys` and `/proc`. Never opens the USB device.

  Every function takes an optional `root` (default `"/"`) so tests can point
  it at a fake tree.

  Without root, `/proc/<pid>/fd` of other users' processes is unreadable, so
  `users/2` can't see their open file handles. Mounts and holders are still
  visible.
  """

  defmodule Mux do
    @moduledoc "A connected mux, as sysfs describes it."
    @enforce_keys [:serial, :sysfs_path, :busnum, :devnum]
    defstruct [:serial, :product, :manufacturer, :sysfs_path, :busnum, :devnum]

    @type t :: %__MODULE__{
            serial: String.t(),
            product: String.t(),
            manufacturer: String.t(),
            sysfs_path: Path.t(),
            busnum: pos_integer(),
            devnum: pos_integer()
          }
  end

  @type block :: %{
          name: String.t(),
          path: Path.t(),
          dev: String.t(),
          sectors: non_neg_integer(),
          sysfs_path: Path.t(),
          partitions: [%{name: String.t(), path: Path.t(), dev: String.t(), sysfs_path: Path.t()}]
        }

  @type user ::
          {:mounted, device :: Path.t(), mountpoint :: Path.t()}
          | {:open, pid :: pos_integer(), command :: String.t() | nil, device :: Path.t()}
          | {:holder, device :: Path.t(), holder :: String.t()}

  # udev workers' command names: systemd >= 251, older systemd, eudev.
  @udev_workers ["(udev-worker)", "systemd-udevd", "udevd"]

  @vendor_id "0424"
  @product_id "4041"
  @manufacturers ["Linux Automation GmbH", "Pengutronix"]

  @doc "All connected USB-SD-Muxes (any model), sorted by serial."
  @spec list_muxes(Path.t()) :: [Mux.t()]
  def list_muxes(root \\ "/") do
    root
    |> Path.join("sys/bus/usb/devices/*")
    |> Path.wildcard()
    |> Enum.reject(&String.contains?(Path.basename(&1), ":"))
    |> Enum.flat_map(&read_mux/1)
    |> Enum.sort_by(& &1.serial)
  end

  defp read_mux(dir) do
    with @vendor_id <- attr(dir, "idVendor"),
         @product_id <- attr(dir, "idProduct"),
         manufacturer when manufacturer in @manufacturers <- attr(dir, "manufacturer"),
         "usb-sd-mux" <> _ = product <- attr(dir, "product"),
         serial when is_binary(serial) <- attr(dir, "serial"),
         busnum when is_integer(busnum) <- int_attr(dir, "busnum"),
         devnum when is_integer(devnum) <- int_attr(dir, "devnum") do
      [
        %Mux{
          serial: serial,
          product: product,
          manufacturer: manufacturer,
          sysfs_path: dir,
          busnum: busnum,
          devnum: devnum
        }
      ]
    else
      _ -> []
    end
  end

  @doc "The connected mux with this serial, or `nil`."
  @spec find_mux(String.t(), Path.t()) :: Mux.t() | nil
  def find_mux(serial, root \\ "/"), do: Enum.find(list_muxes(root), &(&1.serial == serial))

  @doc "The kernel driver bound to the mux's mass-storage interface."
  @spec kernel_driver(Mux.t()) :: {:ok, String.t()} | :none
  def kernel_driver(%Mux{} = mux) do
    case File.read_link(Path.join(interface_dir(mux), "driver")) do
      {:ok, target} -> {:ok, Path.basename(target)}
      {:error, _} -> :none
    end
  end

  @doc """
  The card reader's block device, once `usb-storage` and `sd` have probed it.
  `sectors` is 0 while no card is connected to the reader (DUT or off mode).
  """
  @spec block_device(Mux.t()) :: {:ok, block()} | :none
  def block_device(%Mux{} = mux) do
    case Path.wildcard(Path.join(interface_dir(mux), "host*/target*/*/block/*")) do
      [dir | _] ->
        name = Path.basename(dir)

        {:ok,
         %{
           name: name,
           path: "/dev/" <> name,
           dev: attr(dir, "dev"),
           sectors: int_attr(dir, "size") || 0,
           sysfs_path: dir,
           partitions: partitions(dir, name)
         }}

      [] ->
        :none
    end
  end

  defp partitions(dir, name) do
    Path.join(dir, name <> "*")
    |> Path.wildcard()
    |> Enum.filter(&File.exists?(Path.join(&1, "partition")))
    |> Enum.map(fn p ->
      %{name: Path.basename(p), path: "/dev/" <> Path.basename(p), dev: attr(p, "dev"), sysfs_path: p}
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Everything using the card's block device or its partitions: mounts (by
  device number, from mountinfo), open file handles (from `/proc/*/fd`), and
  holders such as device-mapper. An empty list means nothing visible is
  using it.
  """
  @spec users(block(), Path.t()) :: [user()]
  def users(block, root \\ "/") do
    devices = [block | block.partitions]
    mounts(devices, root) ++ open_files(devices, root) ++ holders(devices)
  end

  @doc """
  Whether a user is a udev worker probing the disk. After every reprobe udev,
  where it runs, opens the disk and each partition to identify filesystems,
  which takes a while on a slow link.
  """
  @spec udev_probe?(user()) :: boolean()
  def udev_probe?({:open, _pid, command, _device}), do: command in @udev_workers
  def udev_probe?(_user), do: false

  @doc """
  Whether udev has finished with the card's block device: true when there is
  no udev (`/run/udev` absent, as on Nerves), or when udev's event queue is
  empty and udev has recorded the disk in its database.

  udev deletes a device's record on remove and writes it back after
  processing the add. The kernel queues the partitions' events along with the
  disk's, so an empty queue then means those are done too. It only reads
  world-readable files under `/run/udev`, so it works without root. Watching
  udev workers' open file handles can't: those come in waves with gaps in
  between, and other users' handles are invisible without root.
  """
  @spec udev_settled?(block(), Path.t()) :: boolean()
  def udev_settled?(block, root \\ "/") do
    udev = Path.join(root, "run/udev")

    cond do
      not File.dir?(udev) -> true
      File.exists?(Path.join(udev, "queue")) -> false
      true -> File.exists?(Path.join(udev, "data/b" <> block.dev))
    end
  end

  defp mounts(devices, root) do
    by_dev = Map.new(devices, &{&1.dev, &1.path})

    case File.read(Path.join(root, "proc/self/mountinfo")) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case String.split(line, " ") do
            [_id, _parent, dev, _fs_root, mountpoint | _] when is_map_key(by_dev, dev) ->
              [{:mounted, Map.fetch!(by_dev, dev), unescape(mountpoint)}]

            _ ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp open_files(devices, root) do
    paths = MapSet.new(devices, & &1.path)

    Path.join(root, "proc/[0-9]*/fd/*")
    |> Path.wildcard()
    |> Enum.flat_map(fn link ->
      case File.read_link(link) do
        {:ok, target} ->
          if MapSet.member?(paths, target) do
            proc = link |> Path.dirname() |> Path.dirname()
            [{:open, proc |> Path.basename() |> String.to_integer(), attr(proc, "comm"), target}]
          else
            []
          end

        {:error, _} ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp holders(devices) do
    for d <- devices, holder <- Path.wildcard(Path.join(d.sysfs_path, "holders/*")) do
      {:holder, d.path, Path.basename(holder)}
    end
  end

  # mountinfo escapes space, tab, newline and backslash as octal.
  defp unescape(path), do: Regex.replace(~r/\\([0-7]{3})/, path, fn _, oct -> <<String.to_integer(oct, 8)>> end)

  defp interface_dir(%Mux{sysfs_path: dir}), do: Path.join(dir, Path.basename(dir) <> ":1.0")

  defp attr(dir, name) do
    case File.read(Path.join(dir, name)) do
      {:ok, value} -> String.trim(value)
      {:error, _} -> nil
    end
  end

  defp int_attr(dir, name) do
    with value when is_binary(value) <- attr(dir, name),
         {n, ""} <- Integer.parse(value) do
      n
    else
      _ -> nil
    end
  end
end
