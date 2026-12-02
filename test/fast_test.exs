defmodule UsbSdMux.FastTest do
  use ExUnit.Case, async: true

  alias UsbSdMux.{BOT, Disk, Fast, FakeUSB, USB2642}

  defp bot(opts \\ []) do
    fake = FakeUSB.start(opts)
    {:ok, dev} = FakeUSB.open(FakeUSB.device_ref(fake))
    {fake, %BOT{dev: dev, iface: 0, ep_in: 0x82, ep_out: 0x02, usb: FakeUSB}}
  end

  describe "USB2642 commands match usbsdmux/usb2642.py byte for byte" do
    # Expected bytes generated with usbsdmux's _get_SCSI_cmd_I2C_write{,_read}.
    test "I2C write of [0x01, 0x09] to 0x20" do
      assert USB2642.i2c_write_cdb(0x20, <<0x01, 0x09>>) == Base.decode16!("CF234000000200000000000000000000")
    end

    test "I2C write-read of register 0x00 from 0x20, 1 byte" do
      assert USB2642.i2c_write_read_cdb(0x20, <<0x00>>, 1) == Base.decode16!("CF224041000101000000000000000000")
    end

    test "SD register read (CID)" do
      assert USB2642.sd_register_cdb(0x18, 16) == Base.decode16!("CF180000100000000000000000000000")
    end
  end

  describe "decoding (values read from a real FAST and card)" do
    test "mode from the input register" do
      assert Fast.decode_mode(0x09) == :dut
      assert Fast.decode_mode(0x0E) == :off
      assert Fast.decode_mode(0x00) == :host
      assert Fast.decode_mode(0x39) == :dut
    end

    test "CID: month is not off by one (usbsdmux adds 1)" do
      assert Fast.decode_cid(Base.decode16!("035344534130384780D0F1CCF4016400")) == %{
               manufacturer_id: 0x03,
               oem_id: "SD",
               product_name: "SA08G",
               revision: "8.0",
               serial: 3_505_507_572,
               manufactured: {2022, 4}
             }
    end

    test "CSD v2 capacity" do
      assert Fast.csd_capacity(Base.decode16!("400E00325B5900003B377F800A404000")) == 7_948_206_080
    end
  end

  describe "against the simulated FAST" do
    test "power-on state is driven as outputs without leaving DUT" do
      {fake, bot} = bot()
      assert :ok = Fast.check_model(bot)
      assert :ok = Fast.assure_default_state(bot)
      assert %{1 => 0x09, 3 => 0xC0} = FakeUSB.regs(fake)
      assert {:ok, :dut} = Fast.mode(bot)
    end

    test "switching walks through off and lands in the target mode" do
      {_fake, bot} = bot()
      :ok = Fast.assure_default_state(bot)

      for target <- [:off, :host, :dut] do
        assert :ok = Fast.switch(bot, target)
        assert {:ok, ^target} = Fast.mode(bot)
      end
    end

    test "GPIOs pull low and release without touching the mux bits" do
      {fake, bot} = bot()
      :ok = Fast.assure_default_state(bot)
      assert :ok = Fast.set_gpio(bot, 0, :low)
      assert {:ok, :low} = Fast.gpio(bot, 0)
      assert {:ok, :high} = Fast.gpio(bot, 1)
      assert %{1 => 0x29} = FakeUSB.regs(fake)
      assert :ok = Fast.set_gpio(bot, 0, :high)
      assert %{1 => 0x09} = FakeUSB.regs(fake)
    end

    test "a known output value saves the read-modify-write reads", %{} do
      {fake, bot} = bot()
      :ok = Fast.assure_default_state(bot)
      reads = fn -> Enum.count(FakeUSB.calls(fake), &match?({:bulk_in, 0x82, 512}, &1)) end
      before = reads.()
      assert {:ok, 0x00} = Fast.switch_from(bot, :host, output: 0x09, power_down_ms: 0)
      assert reads.() == before
      assert {:ok, 0x09} = Fast.switch_from(bot, :dut, output: 0x00, power_down_ms: 0)
      assert {:ok, :dut} = Fast.mode(bot)
    end

    test "wait_ready gives up at its deadline" do
      {_fake, bot} = bot()
      {us, result} = :timer.tc(fn -> BOT.wait_ready(bot, 100) end)
      assert {:error, {:card_not_ready, %{key: 2, asc: 0x3A}}} = result
      assert us < 1_000_000
    end

    test "card_info polls the reader ready first, then reads the registers" do
      {_fake, bot} = bot()
      :ok = Fast.assure_default_state(bot)
      assert {:error, {:not_in_host_mode, :dut}} = Fast.card_info(bot)
      :ok = Fast.switch(bot, :host)
      assert {:ok, %{cid: %{product_name: "SA08G"}, capacity_bytes: 7_948_206_080}} = Fast.card_info(bot)
    end

    test "a Classic (or anything else) is refused" do
      {_fake, bot} = bot(model: "sdmux HS-SD/MMC")
      assert {:error, {:unsupported_model, "sdmux HS-SD/MMC"}} = Fast.check_model(bot)
    end
  end

  describe "raw disk" do
    setup do
      {fake, bot} = bot(blocks: 1000)
      :ok = Fast.assure_default_state(bot)
      :ok = Fast.switch(bot, :host)
      {:ok, disk} = Disk.open(bot, max_blocks: 7)
      %{fake: fake, disk: disk}
    end

    test "capacity", %{disk: disk} do
      assert %Disk{block_size: 512, block_count: 1000} = disk
      assert Disk.size(disk) == 512_000
    end

    test "chunking and command encoding" do
      assert Disk.chunks(10, 16, 7) == [{10, 7}, {17, 7}, {24, 2}]
      assert Disk.chunks(0, 0, 7) == []
      assert Disk.rw_cdb(0x28, 0x01020304, 0x0506) == <<0x28, 0, 1, 2, 3, 4, 0, 5, 6, 0>>
    end

    test "reads across command boundaries", %{disk: disk} do
      assert {:ok, data} = Disk.read(disk, 5, 16)
      assert data == IO.iodata_to_binary(for lba <- 5..20, do: FakeUSB.pattern(lba))
    end

    test "writes land and read back", %{fake: fake, disk: disk} do
      payload = :crypto.strong_rand_bytes(512 * 15)
      assert :ok = Disk.write(disk, 100, payload)
      assert {:ok, ^payload} = Disk.read(disk, 100, 15)
      assert FakeUSB.block(fake, 99) == FakeUSB.pattern(99)
      assert FakeUSB.block(fake, 115) == FakeUSB.pattern(115)
    end

    test "write_stream zero-pads the last block", %{fake: fake, disk: disk} do
      stream = ["abc", :binary.copy(<<1>>, 7000), "xyz"]
      assert {:ok, 14} = Disk.write_stream(disk, stream, 200)
      {:ok, data} = Disk.read(disk, 200, 14)
      expected = "abc" <> :binary.copy(<<1>>, 7000) <> "xyz"
      assert binary_part(data, 0, byte_size(expected)) == expected
      assert binary_part(data, byte_size(expected), 14 * 512 - byte_size(expected)) =~ ~r/^\0+$/
      assert FakeUSB.block(fake, 214) == FakeUSB.pattern(214)
    end

    test "verify_stream finds the first differing block", %{disk: disk} do
      image = [:binary.copy(<<1>>, 512 * 20), "x"]
      {:ok, 21} = Disk.write_stream(disk, image, 300)
      assert :ok = Disk.verify_stream(disk, image, 300)

      other = [:binary.copy(<<1>>, 512 * 12), :binary.copy(<<2>>, 512 * 8), "x"]
      assert {:error, {:mismatch, 312}} = Disk.verify_stream(disk, other, 300)
      assert {:error, {:mismatch, 320}} = Disk.verify_stream(disk, [:binary.copy(<<1>>, 512 * 20), "y"], 300)
    end

    test "bounds and alignment", %{disk: disk} do
      assert {:error, :out_of_range} = Disk.read(disk, 995, 10)
      assert {:error, :out_of_range} = Disk.write(disk, 999, :binary.copy(<<0>>, 1024))
      assert {:error, :unaligned} = Disk.write(disk, 0, "short")
    end
  end
end
