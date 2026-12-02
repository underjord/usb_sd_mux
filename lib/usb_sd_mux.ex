defmodule UsbSdMux do
  @moduledoc """
  Control a Linux Automation USB-SD-Mux FAST from Elixir over raw USB, via
  `BodgeUSB`.

  A port of `UsbSdMuxFast` from https://github.com/linux-automation/usbsdmux.
  Instead of going through the kernel's `sg` driver, it speaks USB Mass
  Storage Bulk-Only Transport directly, so the host needs no `sg` module and
  no Python. Only the FAST is supported. The Classic uses a different GPIO
  expander and is refused.

  ## Usage

  Start one process per mux, keyed by its USB serial (printed on the label),
  under your supervision tree:

      children = [{UsbSdMux, serial: "00048.01463"}]

  Then address it by serial:

      :ok = UsbSdMux.switch("00048.01463", :host)
      {:ok, "/dev/sda"} = UsbSdMux.await_card("00048.01463")
      # ... write an image to /dev/sda, unmount, sync ...
      :ok = UsbSdMux.switch("00048.01463", :dut)

  `list/0` shows which muxes are connected.

  ## How it behaves

    * Every hardware operation runs a session. It detaches the kernel's
      `usb-storage` driver, talks to the card reader directly, and reattaches
      the driver. The card's block device disappears for the duration. The
      kernel then recreates it and scans partitions, and udev (where it runs)
      probes them. After a switch to host, `await_card/2` waits for all of
      that. Find the disk with `await_card/2` or `status/1`, not a fixed
      `/dev/sdX` name: that name can change.
    * A session refuses to start while the card's block device or a partition
      is in use, with `{:error, {:busy, users}}`. Mounts and device-mapper
      holders refuse at once. Open file handles get a grace period first
      (`open_grace:`, 3 s). udev's probing doesn't count: it is read-only and
      udev redoes it after the next reprobe. With no card on the reader's side
      (DUT or off mode) there is nothing to check. Pass `force: true` to skip
      the check. Without root, other users' open file handles aren't visible.
    * Each USB device instance gets its model check and power-on fix-up once.
      After that a mode read is one register read, and a switch is one read
      plus its writes and the power-down wait.
    * `mode/2` answers from a cache when it can, so it doesn't disturb the
      block device. The cache assumes this process is the only thing switching
      the mux. Pass `refresh: true` to read the hardware.
    * If a session dies without reattaching the kernel driver (a killed process
      or a crashed device engine), the mux process repairs that after the
      session, at start and at shutdown. `repair/1` does it on demand.
    * Replugs are noticed through bodge_usb's hotplug events, or on the next
      call when those aren't available. `subscribe/1` delivers
      `{:usb_sd_mux, serial, :connected | :disconnected}`.
    * Runs without root given read/write on the mux's `/dev/bus/usb` node,
      which is enough to detach and reattach the kernel driver.
    * `with_raw_disk/3` reads and writes the card over the same transport, for
      hosts without `usb-storage`/`sd`. `flash/3` builds on it to write an
      image and hand the card to the DUT in one session.
    * The kernel's `usb-storage` waits `delay_use` seconds (default 1) after
      binding before it scans the reader. Every session pays that before the
      disk reappears. `usb-storage.delay_use=0` on the kernel command line, or
      writing 0 to `/sys/module/usb_storage/parameters/delay_use`, removes it
      for all USB storage devices.

  The lower layers are public too: `UsbSdMux.BOT` (the transport),
  `UsbSdMux.Fast` (the mux's control logic), `UsbSdMux.Disk` (raw block I/O)
  and `UsbSdMux.Sysfs` (discovery and the busy check).
  """

  alias UsbSdMux.{Disk, Server, Sysfs}

  @typedoc "A mux process: its USB serial, a pid, or a registered name."
  @type server :: String.t() | GenServer.server()
  @type mode :: :dut | :host | :off

  @call_timeout 60_000

  @doc "Connected USB-SD-Muxes (any model), from sysfs. Doesn't touch the devices."
  @spec list(Path.t()) :: [Sysfs.Mux.t()]
  defdelegate list(root \\ "/"), to: Sysfs, as: :list_muxes

  @doc """
  Start a mux process. Options:

    * `:serial` (required) - the mux's USB serial.
    * `:name` - process name; defaults to registering the serial, so the
      serial can be passed wherever a `t:server/0` is expected.
    * `:hotplug` - watch the kernel's netlink hotplug events (default
      `true`). If the socket can't be opened, replugs are noticed on the next
      call instead, from sysfs.
    * `:power_down_ms` - how long every switch keeps the card disconnected
      and unpowered before connecting it to the new side (default 1000, as
      usbsdmux). There is no feedback on the card's supply, so this is a
      fixed delay. Too short, and a card that switched to 1.8 V UHS
      signalling may not reset. Test with your cards and DUTs before
      lowering it.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  defdelegate start_link(opts), to: Server

  @doc false
  defdelegate child_spec(opts), to: Server

  @doc """
  Connection state, cached mode, kernel driver and block device. Reads sysfs
  only.
  """
  @spec status(server()) :: map()
  def status(server), do: call(server, :status)

  @doc """
  The mux mode. Cached after any operation that learns it. Options:
  `refresh: true` to read the hardware, `force: true` to read it even while
  the block device is busy.
  """
  @spec mode(server(), keyword()) :: {:ok, mode()} | {:error, term()}
  def mode(server, opts \\ []), do: call(server, {:mode, opts})

  @doc """
  Switch the card to the DUT, the host, or neither. Takes over a second: the
  card is always disconnected and powered down first. Options: `force: true`.
  """
  @spec switch(server(), mode(), keyword()) :: :ok | {:error, term()}
  def switch(server, mode, opts \\ []) when mode in [:dut, :host, :off],
    do: call(server, {:switch, mode, opts})

  @doc """
  Wait until the card has settled as a block device after a switch to host.
  Returns the disk's path, e.g. `{:ok, "/dev/sda"}`. `status/1` lists the
  partitions. Polls every #{10} ms.

  Settled means:

    * The kernel shows the disk with media and has scanned its partitions.
      The size is published first and the scan runs under the disk's open
      lock, so once there is a size this opens and closes the disk to wait
      the scan out. A card without a partition table works too.
    * udev has processed the disk (see `UsbSdMux.Sysfs.udev_settled?/2`), so
      its `/dev/disk/by-*` links exist. Immediately true without udev, as on
      Nerves. On a desktop this is most of the wait: udev probes every
      partition after each reprobe.

  Options: `timeout:` (default 30 s; an integer second argument means the
  same), and `udev: false` to return once the kernel is done, without
  waiting for udev. Writing to the disk while udev probes it is harmless.

  For flashing images in a loop, `flash/3` skips all of this.
  """
  @spec await_card(server(), timeout() | keyword()) :: {:ok, Path.t()} | {:error, term()}
  def await_card(server, opts \\ [])
  def await_card(server, timeout) when is_integer(timeout), do: await_card(server, timeout: timeout)

  def await_card(server, opts) when is_list(opts) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 30_000)
    await_card_until(server, deadline, Keyword.get(opts, :udev, true), nil)
  end

  @await_poll_ms 10

  # `scanned` is nil until the partition scan has been waited out, then the
  # partition names seen right after.
  defp await_card_until(server, deadline, udev?, scanned) do
    # Mode first: right after a switch away from host, the kernel may not have
    # re-probed yet and can still show the old disk.
    case status(server) do
      %{mode: mode} when mode in [:dut, :off] ->
        {:error, {:not_in_host_mode, mode}}

      %{block_device: {:ok, %{sectors: sectors, path: path} = block}, root: root} when sectors > 0 ->
        names = Enum.map(block.partitions, & &1.name)

        cond do
          scanned == nil ->
            wait_for_partition_scan(Path.join(root, path))
            await_card_until(server, deadline, udev?, names)

          # The scan finished after the names were read: look again.
          names != scanned ->
            poll_again(server, deadline, udev?, names)

          not udev? or Sysfs.udev_settled?(block, root) ->
            {:ok, path}

          true ->
            poll_again(server, deadline, udev?, names)
        end

      _ ->
        poll_again(server, deadline, udev?, nil)
    end
  end

  # Blocks on the disk's open_mutex while the kernel scans partitions (or does
  # the scan itself if it gets the lock first). Errors just mean "not yet".
  defp wait_for_partition_scan(path) do
    case File.open(path, [:read, :raw, :binary]) do
      {:ok, io} -> File.close(io)
      {:error, _} -> :ok
    end
  end

  defp poll_again(server, deadline, udev?, scanned) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :timeout}
    else
      Process.sleep(@await_poll_ms)
      await_card_until(server, deadline, udev?, scanned)
    end
  end

  @doc """
  Write an image to the card and hand it over, in one session: switch to
  host, wait for the card, write it raw, optionally verify, then switch to
  `then:` (default `:dut`).

  The kernel never sees the card, so there's no `usb-storage` reprobe,
  partition scan or udev pass. That makes it the fast path for flashing in
  a loop. `image` is a file path or an enumerable of binaries. The last
  block is zero-padded.

  Options:

    * `verify: true` - read everything back and compare. An enumerable must
      then be re-enumerable, like a `File.Stream`.
    * `then:` - `:dut` (default), `:off`, or `:host`.
    * `power_down_ms:`, `max_blocks:`, `force:` - as for `switch/3` and
      `with_raw_disk/3`.

  Returns `{:ok, %{bytes:, blocks:, write_ms:, verify_ms:}}`.
  """
  @spec flash(server(), Path.t() | Enumerable.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def flash(server, image, opts \\ []) do
    source =
      if is_binary(image),
        do: fn -> File.stream!(image, Keyword.get(opts, :max_blocks, 2048) * 512) end,
        else: fn -> image end

    call(server, {:flash, source, opts}, :infinity)
  end

  @doc """
  Read open-drain GPIO 0 or 1: `:low` when pulled down, `:high` when
  released. Reads the pin, so it also sees something external pulling it low.
  """
  @spec gpio(server(), 0 | 1, keyword()) :: {:ok, :low | :high} | {:error, term()}
  def gpio(server, n, opts \\ []) when n in [0, 1], do: call(server, {:gpio, n, opts})

  @doc "Pull open-drain GPIO 0 or 1 low, or release it (`:high`)."
  @spec set_gpio(server(), 0 | 1, :low | :high, keyword()) :: :ok | {:error, term()}
  def set_gpio(server, n, level, opts \\ []) when n in [0, 1] and level in [:low, :high],
    do: call(server, {:set_gpio, n, level, opts})

  @doc "Raw TCA6408 expander registers, for debugging."
  @spec registers(server(), keyword()) :: {:ok, map()} | {:error, term()}
  def registers(server, opts \\ []), do: call(server, {:registers, opts})

  @doc "The card's CID (decoded), capacity, and raw SCR/CID/CSD. Host mode only."
  @spec card_info(server(), keyword()) :: {:ok, map()} | {:error, term()}
  def card_info(server, opts \\ []), do: call(server, {:card_info, opts})

  @doc """
  Run `fun` with raw block access to the card (`UsbSdMux.Disk`). Host mode
  only. `fun` runs inside the mux process and blocks it, so it must not call
  back into the same mux.

  Options:

    * `reattach: false` - leave the kernel driver off the card reader
      afterwards, so the kernel doesn't probe the card. That lasts until the
      next operation or a restart of the mux process.
    * `max_blocks:` - blocks per SCSI command (default 2048, 1 MiB).
    * `force: true` - skip the busy check.

      UsbSdMux.with_raw_disk("00048.01463", fn disk ->
        UsbSdMux.Disk.write_stream(disk, File.stream!("image.img", 1_048_576))
      end)
  """
  @spec with_raw_disk(server(), (Disk.t() -> result), keyword()) :: result | {:error, term()} when result: term()
  def with_raw_disk(server, fun, opts \\ []) when is_function(fun, 1),
    do: call(server, {:with_raw_disk, fun, opts}, :infinity)

  @doc """
  Bind a kernel driver to the card reader again if none is bound. Returns the
  driver now bound, or `:none` when the kernel has no driver for it.
  """
  @spec repair(server()) :: {:ok, String.t()} | :none | {:error, term()}
  def repair(server), do: call(server, :repair)

  @doc "Receive `{:usb_sd_mux, serial, :connected | :disconnected}` messages."
  @spec subscribe(server()) :: :ok
  def subscribe(server), do: call(server, {:subscribe, self()})

  defp call(server, message, timeout \\ @call_timeout),
    do: GenServer.call(whereis(server), message, timeout)

  defp whereis(serial) when is_binary(serial), do: Server.via(serial)
  defp whereis(server), do: server
end
