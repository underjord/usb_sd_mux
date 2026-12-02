defmodule UsbSdMux.Fast do
  @moduledoc """
  USB-SD-Mux FAST control logic over an open `UsbSdMux.BOT` session: the
  TCA6408 GPIO expander behind the USB2642's I2C tunnel. A port of
  `UsbSdMuxFast` from https://github.com/linux-automation/usbsdmux.

  This is the low-level layer. Most code should use `UsbSdMux`, which adds
  serialisation, the busy check, mode caching and kernel driver repair.
  """

  import Bitwise

  alias UsbSdMux.{BOT, USB2642}

  @model "sdFST HS-SD/MMC"

  @tca6408 0x20
  @reg_input 0x00
  @reg_output 0x01
  @reg_polarity 0x02
  @reg_config 0x03

  @select_dut 0x01
  @pwr_disable 0x02
  @dat_disable 0x04
  @card_removed 0x08
  @mux_mask 0x0F
  @gpios %{0 => 0x20, 1 => 0x10}
  @driven_pins 0x3F

  # Same wait as usbsdmux mode_disconnect(): let the card's supply drop.
  @power_down_ms 1000

  @type mode :: :dut | :host | :off

  @doc "Check via SCSI INQUIRY that this is a FAST. The Classic uses a different expander."
  @spec check_model(BOT.t()) :: :ok | {:error, term()}
  def check_model(bot) do
    case BOT.inquiry(bot) do
      {:ok, %{product: @model}} -> :ok
      {:ok, %{product: other}} -> {:error, {:unsupported_model, other}}
      err -> err
    end
  end

  @doc """
  After power-on all expander pins are inputs and pull resistors hold the
  default (DUT). Drive the same state as outputs before any
  read-modify-write, or the default is lost. Mirrors
  `UsbSdMuxFast._assure_default_state()`.
  """
  @spec assure_default_state(BOT.t()) :: :ok | {:error, term()}
  def assure_default_state(bot) do
    case read_reg(bot, @reg_config) do
      {:ok, 0xFF} ->
        with :ok <- write_reg(bot, @reg_output, @select_dut ||| @card_removed) do
          write_reg(bot, @reg_config, 0xFF &&& bnot(@driven_pins))
        end

      {:ok, _} ->
        :ok

      err ->
        err
    end
  end

  @doc "Current mode, read back from the expander's input register."
  @spec mode(BOT.t()) :: {:ok, mode()} | {:error, term()}
  def mode(bot) do
    with {:ok, input} <- read_reg(bot, @reg_input), do: {:ok, decode_mode(input)}
  end

  @doc "The expander's output register: the mux bits and GPIO levels currently driven."
  @spec output(BOT.t()) :: {:ok, byte()} | {:error, term()}
  def output(bot), do: read_reg(bot, @reg_output)

  @doc """
  Switch the card. Always disconnects first and waits for the card to power
  down, as usbsdmux does.

  Options:

    * `:power_down_ms` - the wait (default #{@power_down_ms}). There is no
      feedback on the card's supply, so this is a fixed delay. Too short, and
      a card that switched to 1.8 V UHS signalling may not reset.
    * `:output` - the current output register value (see `output/1`), when
      the caller knows it. That saves reading it back before each write.
  """
  @spec switch(BOT.t(), mode(), keyword()) :: :ok | {:error, term()}
  def switch(bot, target, opts \\ []) do
    with {:ok, _output} <- switch_from(bot, target, opts), do: :ok
  end

  @doc "Like `switch/3`, returning the new output register value."
  @spec switch_from(BOT.t(), mode(), keyword()) :: {:ok, byte()} | {:error, term()}
  def switch_from(bot, target, opts) when target in [:dut, :host, :off] do
    disconnected = @dat_disable ||| @pwr_disable ||| @card_removed

    with {:ok, out} <- known_output(bot, opts),
         {:ok, out} <- write_bits(bot, out, disconnected, @mux_mask),
         :ok <- Process.sleep(Keyword.get(opts, :power_down_ms, @power_down_ms)) do
      case target do
        :off ->
          {:ok, out}

        :host ->
          write_bits(bot, out, 0, @mux_mask)

        :dut ->
          # Select the DUT while still disconnected, to avoid glitches.
          with {:ok, out} <- write_bits(bot, out, @select_dut ||| disconnected, @mux_mask) do
            write_bits(bot, out, @select_dut ||| @card_removed, @mux_mask)
          end
      end
    end
  end

  @doc """
  Read an open-drain GPIO (0 or 1): `:low` when pulled down, `:high` when
  released. Reads the pin, so it also sees something external pulling it low.
  """
  @spec gpio(BOT.t(), 0 | 1) :: {:ok, :low | :high} | {:error, term()}
  def gpio(bot, n) when is_map_key(@gpios, n) do
    bit = Map.fetch!(@gpios, n)
    with {:ok, input} <- read_reg(bot, @reg_input), do: {:ok, if((input &&& bit) != 0, do: :low, else: :high)}
  end

  @doc "Pull an open-drain GPIO low, or release it (`:high`). Takes `output:` like `switch/3`."
  @spec set_gpio(BOT.t(), 0 | 1, :low | :high, keyword()) :: :ok | {:error, term()}
  def set_gpio(bot, n, level, opts \\ []) when is_map_key(@gpios, n) and level in [:low, :high] do
    bit = Map.fetch!(@gpios, n)

    with {:ok, out} <- known_output(bot, opts),
         {:ok, _out} <- write_bits(bot, out, if(level == :low, do: bit, else: 0), bit) do
      :ok
    end
  end

  @doc "Raw TCA6408 registers, for debugging."
  @spec registers(BOT.t()) ::
          {:ok, %{input: byte(), output: byte(), polarity: byte(), config: byte()}} | {:error, term()}
  def registers(bot) do
    regs = [input: @reg_input, output: @reg_output, polarity: @reg_polarity, config: @reg_config]

    Enum.reduce_while(regs, {:ok, %{}}, fn {name, reg}, {:ok, acc} ->
      case read_reg(bot, reg) do
        {:ok, v} -> {:cont, {:ok, Map.put(acc, name, v)}}
        err -> {:halt, err}
      end
    end)
  end

  @doc "Read the card's SCR, CID and CSD registers. Host mode only."
  @spec card_info(BOT.t()) :: {:ok, map()} | {:error, term()}
  def card_info(bot) do
    case mode(bot) do
      {:ok, :host} ->
        with :ok <- BOT.wait_ready(bot),
             {:ok, scr} <- USB2642.read_sd_register(bot, :scr),
             {:ok, cid} <- USB2642.read_sd_register(bot, :cid),
             {:ok, csd} <- USB2642.read_sd_register(bot, :csd) do
          {:ok, %{cid: decode_cid(cid), capacity_bytes: csd_capacity(csd), raw: %{scr: scr, cid: cid, csd: csd}}}
        end

      {:ok, other} ->
        {:error, {:not_in_host_mode, other}}

      err ->
        err
    end
  end

  @doc false
  def decode_mode(input) do
    cond do
      (input &&& @pwr_disable) != 0 -> :off
      (input &&& @select_dut) != 0 -> :dut
      true -> :host
    end
  end

  @doc false
  # SD Physical Layer spec CID layout. Month 1 = January, year 0 = 2000.
  def decode_cid(
        <<mid, oid::binary-2, pnm::binary-5, prv_major::4, prv_minor::4, psn::32, _reserved::4, year::8, month::4,
          _crc::7, _::1>>
      ) do
    %{
      manufacturer_id: mid,
      oem_id: oid,
      product_name: pnm,
      revision: "#{prv_major}.#{prv_minor}",
      serial: psn,
      manufactured: {2000 + year, month}
    }
  end

  @doc false
  # CSD version 2.0 (SDHC/SDXC): capacity = (C_SIZE + 1) * 512 KiB.
  def csd_capacity(<<1::2, _::6, _::24, _::12, _::4, _::4, _::6, c_size::22, _::48>>),
    do: (c_size + 1) * 512 * 1024

  def csd_capacity(_other_csd_version), do: nil

  defp known_output(bot, opts) do
    case Keyword.fetch(opts, :output) do
      {:ok, out} -> {:ok, out}
      :error -> output(bot)
    end
  end

  # Set the masked bits of a known output value, write it, return it.
  defp write_bits(bot, out, values, mask) do
    new = (out &&& bnot(mask) &&& 0xFF) ||| (values &&& mask)
    with :ok <- write_reg(bot, @reg_output, new), do: {:ok, new}
  end

  defp read_reg(bot, reg) do
    with {:ok, <<v>>} <- USB2642.i2c_write_read(bot, @tca6408, <<reg>>, 1), do: {:ok, v}
  end

  defp write_reg(bot, reg, value), do: USB2642.i2c_write(bot, @tca6408, <<reg, value>>)
end
