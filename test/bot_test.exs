defmodule UsbSdMux.BOTTest do
  use ExUnit.Case, async: true

  alias BodgeUSB.Descriptor
  alias UsbSdMux.{BOT, FakeUSB, USB2642}

  # A session-less handle on a fresh simulated FAST.
  defp bot(opts \\ []) do
    fake = FakeUSB.start(opts)
    {:ok, dev} = FakeUSB.open(FakeUSB.device_ref(fake))
    {fake, %BOT{dev: dev, iface: 0, ep_in: 0x82, ep_out: 0x02, usb: FakeUSB}}
  end

  defp count(calls, pred), do: Enum.count(calls, pred)
  defp resets(fake), do: count(FakeUSB.calls(fake), &match?({:control, 0x21, 0xFF, 0}, &1))

  describe "framing" do
    test "CBW: signature, little-endian tag and length, IN flag, command length" do
      cbw = BOT.encode_cbw(0x11223344, 512, :in, <<0xCF, 0x22>>)
      assert byte_size(cbw) == 31
      assert <<"USBC", 0x44, 0x33, 0x22, 0x11, 0x00, 0x02, 0x00, 0x00, 0x80, 0, 2, 0xCF, 0x22, rest::binary>> = cbw
      assert rest == :binary.copy(<<0>>, 14)
    end

    test "CBW OUT flag is 0; a 16-byte vendor command says 16" do
      assert <<_::binary-12, 0x00, 0, 16, _::binary>> =
               BOT.encode_cbw(1, 512, :out, USB2642.i2c_write_cdb(0x20, <<1, 9>>))
    end

    test "CSW decodes and rejects garbage" do
      assert {:ok, %{tag: 7, residue: 511, status: 0}} = BOT.decode_csw(<<"USBS", 7::little-32, 511::little-32, 0>>)
      assert {:error, {:bad_csw, _}} = BOT.decode_csw(<<"USBC", 0::72>>)
    end

    test "sense data and INQUIRY strings" do
      assert BOT.decode_sense(<<0x70, 0, 0x06, 0::72, 0x28, 0x00, 0::32>>) == {:ok, %{key: 6, asc: 0x28, ascq: 0}}
      assert {:error, {:short_sense, _}} = BOT.decode_sense(<<0x70, 0>>)

      assert BOT.decode_inquiry(<<0::64, "LinuxAut", "sdFST HS-SD/MMC", 0, "2.09">>) ==
               {:ok, %{vendor: "LinuxAut", product: "sdFST HS-SD/MMC", revision: "2.09"}}
    end

    test "find_interface picks the mass-storage BOT interface's bulk endpoints" do
      %{descriptor: {:ok, desc}} = FakeUSB.device_ref(nil)
      assert BOT.find_interface(desc) == {:ok, {0, 0x82, 0x02}}
      assert BOT.find_interface(%Descriptor.Device{configurations: []}) == {:error, :no_bot_interface}
    end
  end

  describe "commands against the simulated FAST" do
    test "a short I2C read stalls the CSW read; it's cleared and retried" do
      {fake, bot} = bot()
      assert {:ok, <<0xFF>>} = USB2642.i2c_write_read(bot, 0x20, <<3>>, 1)
      calls = FakeUSB.calls(fake)
      assert count(calls, &match?({:clear_halt, 0x82}, &1)) == 1
      assert resets(fake) == 0
    end

    test "zero-length command has no data phase" do
      {fake, bot} = bot()
      # Not in host mode: TUR fails, REQUEST SENSE says medium not present.
      assert {:error, {:not_ready, %{key: 2, asc: 0x3A}}} = BOT.test_unit_ready(bot)
      bulk_ins = for {:bulk_in, _, len} <- FakeUSB.calls(fake), do: len
      # TUR: CSW only (13). REQUEST SENSE: 18 bytes of data, then CSW.
      assert bulk_ins == [13, 18, 13]
    end

    test "device-reported failure is returned without reset recovery" do
      {fake, bot} = bot()
      assert {:error, {:command_failed, _}} = BOT.command(bot, <<0x25, 0::72>>, {:in, 8})
      assert resets(fake) == 0
    end

    for fault <- [:bad_tag, :csw_timeout, :phase_error] do
      test "#{fault} triggers Bulk-Only reset recovery" do
        {fake, bot} = bot()
        FakeUSB.inject(fake, unquote(fault))
        assert {:error, _} = BOT.inquiry(bot)
        assert resets(fake) == 1
        calls = FakeUSB.calls(fake)
        assert {:clear_halt, 0x82} in calls and {:clear_halt, 0x02} in calls
        # The device is usable afterwards.
        assert {:ok, %{product: "sdFST HS-SD/MMC"}} = BOT.inquiry(bot)
      end
    end

    test "a stalled data-in phase is cleared and the CSW still read" do
      {fake, bot} = bot()
      FakeUSB.inject(fake, :stall_data_in)
      assert {:error, {:short_inquiry, <<>>}} = BOT.inquiry(bot)
      assert {:clear_halt, 0x82} in FakeUSB.calls(fake)
      assert resets(fake) == 0
    end
  end

  describe "with_session" do
    test "detaches usb-storage, claims, then gives the interface back" do
      fake = FakeUSB.start()

      assert :inside =
               BOT.with_session(FakeUSB.device_ref(fake), [usb: FakeUSB], fn _ ->
                 assert FakeUSB.driver(fake) == "usbfs"
                 :inside
               end)

      assert FakeUSB.driver(fake) == "usb-storage"
    end

    test "reattaches even when no driver was bound at the start (stale crash state)" do
      fake = FakeUSB.start(driver: nil)
      BOT.with_session(FakeUSB.device_ref(fake), [usb: FakeUSB], fn _ -> :ok end)
      assert FakeUSB.driver(fake) == "usb-storage"
    end

    test "reattaches when the function raises" do
      fake = FakeUSB.start()

      assert_raise RuntimeError, fn ->
        BOT.with_session(FakeUSB.device_ref(fake), [usb: FakeUSB], fn _ -> raise "boom" end)
      end

      assert FakeUSB.driver(fake) == "usb-storage"
    end

    test "reattach: false leaves the interface unbound" do
      fake = FakeUSB.start()
      BOT.with_session(FakeUSB.device_ref(fake), [usb: FakeUSB, reattach: false], fn _ -> :ok end)
      assert FakeUSB.driver(fake) == nil
    end

    test "an interface held by another usbfs user is left alone" do
      fake = FakeUSB.start(driver: "usbfs")
      assert {:error, :ebusy} = BOT.with_session(FakeUSB.device_ref(fake), [usb: FakeUSB], fn _ -> :never end)
      assert FakeUSB.driver(fake) == "usbfs"
    end
  end
end
