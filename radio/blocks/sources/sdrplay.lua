---
-- Source a complex-valued signal from an SDRplay RSP (1, 1A, 2, Duo, or Dx).
-- This source requires the libsdrplay_api or libmirsdrapi-rsp library.
--
-- @category Sources
-- @block SDRplaySource
-- @tparam number frequency Tuning frequency in Hz
-- @tparam number rate Sample rate in Hz
-- @tparam[opt={}] table options Additional startup options, specifying:
--      * `gain_reduction` (int, default 40 dB, range of 20 to 59 dB)
--      * `bandwidth` (number, default closest, choice of 0.200 MHz, 0.300 MHz,
--        0.600 MHz, 1.536 MHz, 5.000 MHz, 6.000 MHz, 7.000 MHz, 8.000 MHz)
--      * `rspduo_input` (string, RSPduo only, default `"tuner1_50ohm"`, choice
--        of `"tuner1_50ohm"`, `"tuner1_hiz"`, `"tuner2_50ohm"`)
--      * `bias_t` (bool, default false, where supported by hardware)
--      * `rf_notch` (bool, default false, where supported by hardware)
--      * `dab_notch` (bool, default false, where supported by hardware)
--      * `ext_ref_output` (bool, default false, RSP2/RSPduo where supported)
--      * `am_notch` (bool, default false, RSPduo only)
--      * `rsp2_input` (string, RSP2 only, choice of `"antenna_a"`,
--        `"antenna_b"`, `"amport_1"`, `"amport_2"`)
--      * `rspdx_antenna` (string, RSPdx only, choice of `"antenna_a"`,
--        `"antenna_b"`, `"antenna_c"`)
--      * `rspdx_hdr_enable` (bool, default false, RSPdx only)
--      * `rspdx_hdr_bandwidth` (string, default `"1.700"`, RSPdx only, choice
--        of `"0.200"`, `"0.500"`, `"1.200"`, `"1.700"`)
--
-- Model-specific options are applied at source startup and are rejected on
-- unsupported hardware instead of being silently ignored.
--
-- @signature > out:ComplexFloat32
--
-- @usage
-- -- Source samples from 91.1 MHz sampled at 2 MHz
-- local src = radio.SDRplaySource(91.1e6, 2e6)
--
-- -- Source samples from 144.390 MHz sampled at 4 MHz, with 0.6 MHz bandwidth
-- local src = radio.SDRplaySource(144.390e6, 4e6, {bandwidth = 0.6e6})
--
-- -- Source samples from 15 MHz sampled at 10 MHz, with 30 dB gain reduction
-- local src = radio.SDRplaySource(15e6, 10e6, {gain_reduction = 30})
--
-- -- Source samples from the RSPduo Tuner 1 Hi-Z input
-- local src = radio.SDRplaySource(760e3, 2e6, {rspduo_input = "tuner1_hiz"})
--
-- -- Source samples from the RSPduo Tuner 2 50-ohm input
-- local src = radio.SDRplaySource(144.390e6, 2e6, {rspduo_input = "tuner2_50ohm"})


-- ------------------------------------------------------------
-- SDRplaySource RSPduo / bandwidth cleanup notes
--
-- This file is based on LuaRadio's stock SDRplaySource.
--
-- Clean fixes included here:
--
--   1. The documented `bandwidth` option is applied correctly
--      in the newer libsdrplay_api path.
--
--   2. Exact SDRplay bandwidth choices match correctly.
--      Example:
--        bandwidth = 0.600e6
--      now selects 0.600 MHz, not the next lower 0.300 MHz.
--
--   3. RSPduo input selection is exposed at source startup:
--        rspduo_input = "tuner1_50ohm"
--        rspduo_input = "tuner1_hiz"
--        rspduo_input = "tuner2_50ohm"
--
--   4. RSPduo Tuner 2 support selects Tuner B before
--      sdrplay_api_SelectDevice().
--
--   5. Additional startup-only SDRplay API options are mapped
--      for RSP1A, RSP2, RSPduo, and RSPdx where the API fields
--      are already declared in this source.
--
-- Runtime retuning, soft-stop files, and GUI control-file polling
-- are intentionally NOT included in this clean version because
-- LuaRadio's stock block model configures blocks before the
-- flowgraph runs.
-- ------------------------------------------------------------

local ffi = require('ffi')

local block = require('radio.core.block')
local platform = require('radio.core.platform')
local debug = require('radio.core.debug')
local types = require('radio.types')
local async = require('radio.core.async')
local pipe = require('radio.core.pipe')

local SDRplaySource = block.factory("SDRplaySource")

function SDRplaySource:instantiate(frequency, rate, options)
    self.frequency = assert(frequency, "Missing argument #1 (frequency)")
    self.rate = assert(rate, "Missing argument #2 (rate)")

    self.options = options or {}

    -- Convert optional Lua boolean options into predictable booleans.
    --
    -- If the option is nil, use the supplied default.
    -- Any non-nil truthy value becomes true.
    -- false stays false.
    local function option_bool(value, default)
        if value == nil then
            return default
        end

        return value and true or false
    end

    self.gain_reduction = self.options.gain_reduction or 40
    self.bandwidth = self.options.bandwidth

    -- RSPduo input selection.
    --
    -- These names are intentionally physical/user-facing.
    --
    --   "tuner1_50ohm" = Tuner 1 50-ohm SMA input
    --   "tuner1_hiz"   = Tuner 1 high-impedance input
    --   "tuner2_50ohm" = Tuner 2 50-ohm SMA input
    --
    -- For non-RSPduo devices this option is ignored unless a
    -- non-default value is supplied, in which case initialize_sdrplay()
    -- will reject it after hardware identification.
    self.rspduo_input = self.options.rspduo_input or "tuner1_50ohm"

    -- --------------------------------------------------------
    -- Additional SDRplay API startup options.
    --
    -- These are startup-time options only. They do not imply runtime
    -- control, because LuaRadio's normal block model configures blocks
    -- before the flowgraph starts.
    --
    -- Shared where supported:
    --   bias_t = true/false
    --   rf_notch = true/false
    --   dab_notch = true/false
    --   ext_ref_output = true/false
    --
    -- RSPduo only:
    --   am_notch = true/false
    --
    -- RSP2 only:
    --   rsp2_input = "antenna_a"
    --   rsp2_input = "antenna_b"
    --   rsp2_input = "amport_1"
    --   rsp2_input = "amport_2"
    --
    -- RSPdx only:
    --   rspdx_antenna = "antenna_a"
    --   rspdx_antenna = "antenna_b"
    --   rspdx_antenna = "antenna_c"
    --
    --   rspdx_hdr_enable = true/false
    --   rspdx_hdr_bandwidth = "0.200"
    --   rspdx_hdr_bandwidth = "0.500"
    --   rspdx_hdr_bandwidth = "1.200"
    --   rspdx_hdr_bandwidth = "1.700"
    -- --------------------------------------------------------
    self.bias_t = option_bool(self.options.bias_t, false)
    self.rf_notch = option_bool(self.options.rf_notch, false)
    self.dab_notch = option_bool(self.options.dab_notch, false)
    self.ext_ref_output = option_bool(self.options.ext_ref_output, false)

    self.am_notch = option_bool(self.options.am_notch, false)

    self.rsp2_input = self.options.rsp2_input

    self.rspdx_antenna = self.options.rspdx_antenna
    self.rspdx_hdr_enable = option_bool(self.options.rspdx_hdr_enable, false)

    -- Use "1.700" as the normal RSPdx HDR bandwidth default, but also
    -- remember whether the user explicitly supplied the option. That lets
    -- non-RSPdx hardware reject rspdx_hdr_bandwidth instead of quietly
    -- accepting an RSPdx-only option.
    self.rspdx_hdr_bandwidth_supplied = self.options.rspdx_hdr_bandwidth ~= nil
    self.rspdx_hdr_bandwidth = self.options.rspdx_hdr_bandwidth or "1.700"

    -- ------------------------------------------------------------
    -- EXPERIMENTAL RUNTIME-CONTROL OPTIONS
    -- ------------------------------------------------------------
    --
    -- These are intentionally for the user's experimental fork only.
    -- They are NOT part of the clean upstream SDRplaySource patch.
    --
    -- retune_file:
    --   Path to a small text file containing the desired station/tuned
    --   frequency in Hz. Example:
    --
    --       echo 760000 > /tmp/rspduo_freq_hz
    --
    -- retune_offset:
    --   Offset added inside SDRplaySource before updating the hardware
    --   center frequency. Example:
    --
    --       retune file says 760000
    --       retune_offset is 50000
    --       hardware center becomes 810000
    --
    -- stop_file:
    --   Path to a file whose existence requests a graceful stop.
    --   Example:
    --
    --       touch /tmp/rspduo_stop
    --
    -- runtime_poll_interval:
    --   Seconds between file polls. Keep this modest so the source does
    --   not waste CPU.
    self.retune_file = self.options.retune_file
    self.retune_offset = tonumber(self.options.retune_offset or 0) or 0
    self.stop_file = self.options.stop_file
    self.runtime_poll_interval = tonumber(self.options.runtime_poll_interval or 0.05) or 0.05
    self.runtime_last_retune_hz = nil

    self:add_type_signature({}, {block.Output("out", types.ComplexFloat32)})
end

function SDRplaySource:get_rate()
    return self.rate
end

local libsdrplay_api_available, libsdrplay_api = pcall(ffi.load, "libsdrplay_api")
local libmirsdrapi_rsp_available, libmirsdrapi_rsp = pcall(ffi.load, "libmirsdrapi-rsp")

-- Prefer newer SDRplay API if available
if libsdrplay_api_available then

ffi.cdef[[
    /************************************/
    /* sdrplay_api_tuner.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_BW_Undefined = 0,
        sdrplay_api_BW_0_200     = 200,
        sdrplay_api_BW_0_300     = 300,
        sdrplay_api_BW_0_600     = 600,
        sdrplay_api_BW_1_536     = 1536,
        sdrplay_api_BW_5_000     = 5000,
        sdrplay_api_BW_6_000     = 6000,
        sdrplay_api_BW_7_000     = 7000,
        sdrplay_api_BW_8_000     = 8000
    } sdrplay_api_Bw_MHzT;

    typedef enum
    {
        sdrplay_api_IF_Undefined = -1,
        sdrplay_api_IF_Zero      = 0,
        sdrplay_api_IF_0_450     = 450,
        sdrplay_api_IF_1_620     = 1620,
        sdrplay_api_IF_2_048     = 2048
    } sdrplay_api_If_kHzT;

    typedef enum
    {
        sdrplay_api_LO_Undefined = 0,
        sdrplay_api_LO_Auto      = 1,
        sdrplay_api_LO_120MHz    = 2,
        sdrplay_api_LO_144MHz    = 3,
        sdrplay_api_LO_168MHz    = 4
    } sdrplay_api_LoModeT;

    typedef enum
    {
        sdrplay_api_EXTENDED_MIN_GR = 0,
        sdrplay_api_NORMAL_MIN_GR   = 20
    } sdrplay_api_MinGainReductionT;

    typedef enum
    {
        sdrplay_api_Tuner_Neither  = 0,
        sdrplay_api_Tuner_A        = 1,
        sdrplay_api_Tuner_B        = 2,
        sdrplay_api_Tuner_Both     = 3,
    } sdrplay_api_TunerSelectT;

    typedef struct
    {
        float curr;
        float max;
        float min;
    } sdrplay_api_GainValuesT;

    typedef struct
    {
        int gRdB;                            // default: 50
        unsigned char LNAstate;              // default: 0
        unsigned char syncUpdate;            // default: 0
        sdrplay_api_MinGainReductionT minGr; // default: sdrplay_api_NORMAL_MIN_GR
        sdrplay_api_GainValuesT gainVals;    // output parameter
    } sdrplay_api_GainT;

    typedef struct
    {
        double rfHz;                         // default: 200000000.0
        unsigned char syncUpdate;            // default: 0
    } sdrplay_api_RfFreqT;

    typedef struct
    {
        unsigned char dcCal;                 // default: 3 (Periodic mode)
        unsigned char speedUp;               // default: 0 (No speedup)
        int trackTime;                       // default: 1    (=> time in uSec = (72 * 3 * trackTime) / 24e6       = 9uSec)
        int refreshRateTime;                 // default: 2048 (=> time in uSec = (72 * 3 * refreshRateTime) / 24e6 = 18432uSec)
    } sdrplay_api_DcOffsetTunerT;

    typedef struct
    {
        sdrplay_api_Bw_MHzT bwType;          // default: sdrplay_api_BW_0_200
        sdrplay_api_If_kHzT ifType;          // default: sdrplay_api_IF_Zero
        sdrplay_api_LoModeT loMode;          // default: sdrplay_api_LO_Auto
        sdrplay_api_GainT gain;
        sdrplay_api_RfFreqT rfFreq;
        sdrplay_api_DcOffsetTunerT dcOffsetTuner;
    } sdrplay_api_TunerParamsT;

    /************************************/
    /* sdrplay_api_control.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_AGC_DISABLE  = 0,
        sdrplay_api_AGC_100HZ    = 1,
        sdrplay_api_AGC_50HZ     = 2,
        sdrplay_api_AGC_5HZ      = 3,
        sdrplay_api_AGC_CTRL_EN  = 4
    } sdrplay_api_AgcControlT;

    typedef enum
    {
        sdrplay_api_ADSB_DECIMATION                  = 0,
        sdrplay_api_ADSB_NO_DECIMATION_LOWPASS       = 1,
        sdrplay_api_ADSB_NO_DECIMATION_BANDPASS_2MHZ = 2,
        sdrplay_api_ADSB_NO_DECIMATION_BANDPASS_3MHZ = 3
    } sdrplay_api_AdsbModeT;

    typedef struct
    {
        unsigned char DCenable;          // default: 1
        unsigned char IQenable;          // default: 1
    } sdrplay_api_DcOffsetT;

    typedef struct
    {
        unsigned char enable;            // default: 0
        unsigned char decimationFactor;  // default: 1
        unsigned char wideBandSignal;    // default: 0
    } sdrplay_api_DecimationT;

    typedef struct
    {
        sdrplay_api_AgcControlT enable;    // default: sdrplay_api_AGC_50HZ
        int setPoint_dBfs;                 // default: -60
        unsigned short attack_ms;          // default: 0
        unsigned short decay_ms;           // default: 0
        unsigned short decay_delay_ms;     // default: 0
        unsigned short decay_threshold_dB; // default: 0
        int syncUpdate;                    // default: 0
    } sdrplay_api_AgcT;

    typedef struct
    {
        sdrplay_api_DcOffsetT dcOffset;
        sdrplay_api_DecimationT decimation;
        sdrplay_api_AgcT agc;
        sdrplay_api_AdsbModeT adsbMode;  //default: sdrplay_api_ADSB_DECIMATION
    } sdrplay_api_ControlParamsT;

    /************************************/
    /* sdrplay_api_rsp1a.h */
    /************************************/

    typedef struct
    {
        unsigned char rfNotchEnable;                              // default: 0
        unsigned char rfDabNotchEnable;                           // default: 0
    } sdrplay_api_Rsp1aParamsT;

    typedef struct
    {
        unsigned char biasTEnable;                   // default: 0
    } sdrplay_api_Rsp1aTunerParamsT;

    /************************************/
    /* sdrplay_api_rsp2.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_Rsp2_ANTENNA_A = 5,
        sdrplay_api_Rsp2_ANTENNA_B = 6,
    } sdrplay_api_Rsp2_AntennaSelectT;

    typedef enum
    {
        sdrplay_api_Rsp2_AMPORT_1 = 1,
        sdrplay_api_Rsp2_AMPORT_2 = 0,
    } sdrplay_api_Rsp2_AmPortSelectT;

    typedef struct
    {
        unsigned char extRefOutputEn;                // default: 0
    } sdrplay_api_Rsp2ParamsT;

    typedef struct
    {
        unsigned char biasTEnable;                   // default: 0
        sdrplay_api_Rsp2_AmPortSelectT amPortSel;    // default: sdrplay_api_Rsp2_AMPORT_2
        sdrplay_api_Rsp2_AntennaSelectT antennaSel;  // default: sdrplay_api_Rsp2_ANTENNA_A
        unsigned char rfNotchEnable;                 // default: 0
    } sdrplay_api_Rsp2TunerParamsT;

    /************************************/
    /* sdrplay_api_rspDuo.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_RspDuoMode_Unknown      = 0,
        sdrplay_api_RspDuoMode_Single_Tuner = 1,
        sdrplay_api_RspDuoMode_Dual_Tuner   = 2,
        sdrplay_api_RspDuoMode_Master       = 4,
        sdrplay_api_RspDuoMode_Slave        = 8,
    } sdrplay_api_RspDuoModeT;

    typedef enum
    {
        sdrplay_api_RspDuo_AMPORT_1 = 1,
        sdrplay_api_RspDuo_AMPORT_2 = 0,
    } sdrplay_api_RspDuo_AmPortSelectT;

    typedef struct
    {
        int extRefOutputEn;                             // default: 0
    } sdrplay_api_RspDuoParamsT;

    typedef struct
    {
        unsigned char biasTEnable;                      // default: 0
        sdrplay_api_RspDuo_AmPortSelectT tuner1AmPortSel; // default: sdrplay_api_RspDuo_AMPORT_2
        unsigned char tuner1AmNotchEnable;              // default: 0
        unsigned char rfNotchEnable;                    // default: 0
        unsigned char rfDabNotchEnable;                 // default: 0
    } sdrplay_api_RspDuoTunerParamsT;

    /************************************/
    /* sdrplay_api_rspDx.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_RspDx_ANTENNA_A = 0,
        sdrplay_api_RspDx_ANTENNA_B = 1,
        sdrplay_api_RspDx_ANTENNA_C = 2,
    } sdrplay_api_RspDx_AntennaSelectT;

    typedef enum
    {
        sdrplay_api_RspDx_HDRMODE_BW_0_200  = 0,
        sdrplay_api_RspDx_HDRMODE_BW_0_500  = 1,
        sdrplay_api_RspDx_HDRMODE_BW_1_200  = 2,
        sdrplay_api_RspDx_HDRMODE_BW_1_700  = 3,
    } sdrplay_api_RspDx_HdrModeBwT;

    typedef struct
    {
        unsigned char hdrEnable;                            // default: 0
        unsigned char biasTEnable;                          // default: 0
        sdrplay_api_RspDx_AntennaSelectT antennaSel;        // default: sdrplay_api_RspDx_ANTENNA_A
        unsigned char rfNotchEnable;                        // default: 0
        unsigned char rfDabNotchEnable;                     // default: 0
    } sdrplay_api_RspDxParamsT;

    typedef struct
    {
        sdrplay_api_RspDx_HdrModeBwT hdrBw;                 // default: sdrplay_api_RspDx_HDRMODE_BW_1_700
    } sdrplay_api_RspDxTunerParamsT;

    /************************************/
    /* sdrplay_api_rx_channel.h */
    /************************************/

    typedef struct
    {
        sdrplay_api_TunerParamsT        tunerParams;
        sdrplay_api_ControlParamsT      ctrlParams;
        sdrplay_api_Rsp1aTunerParamsT   rsp1aTunerParams;
        sdrplay_api_Rsp2TunerParamsT    rsp2TunerParams;
        sdrplay_api_RspDuoTunerParamsT  rspDuoTunerParams;
        sdrplay_api_RspDxTunerParamsT   rspDxTunerParams;
    } sdrplay_api_RxChannelParamsT;

    /************************************/
    /* sdrplay_api_dev.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_ISOCH = 0,
        sdrplay_api_BULK  = 1
    } sdrplay_api_TransferModeT;

    typedef struct
    {
        double fsHz;                        // default: 2000000.0
        unsigned char syncUpdate;           // default: 0
        unsigned char reCal;                // default: 0
    } sdrplay_api_FsFreqT;

    typedef struct
    {
        unsigned int sampleNum;             // default: 0
        unsigned int period;                // default: 0
    } sdrplay_api_SyncUpdateT;

    typedef struct
    {
        unsigned char resetGainUpdate;      // default: 0
        unsigned char resetRfUpdate;        // default: 0
        unsigned char resetFsUpdate;        // default: 0
    } sdrplay_api_ResetFlagsT;

    typedef struct
    {
        double ppm;                         // default: 0.0
        sdrplay_api_FsFreqT fsFreq;
        sdrplay_api_SyncUpdateT syncUpdate;
        sdrplay_api_ResetFlagsT resetFlags;
        sdrplay_api_TransferModeT mode;     // default: sdrplay_api_ISOCH
        unsigned int samplesPerPkt;         // default: 0 (output param)
        sdrplay_api_Rsp1aParamsT rsp1aParams;
        sdrplay_api_Rsp2ParamsT rsp2Params;
        sdrplay_api_RspDuoParamsT rspDuoParams;
        sdrplay_api_RspDxParamsT rspDxParams;
    } sdrplay_api_DevParamsT;

    /************************************/
    /* sdrplay_api_callback.h */
    /************************************/

    typedef enum
    {
        sdrplay_api_GainChange            = 0,
        sdrplay_api_PowerOverloadChange   = 1,
        sdrplay_api_DeviceRemoved         = 2,
        sdrplay_api_RspDuoModeChange      = 3,
    } sdrplay_api_EventT;

    typedef union { } sdrplay_api_EventParamsT;

    typedef struct
    {
        unsigned int firstSampleNum;
        int grChanged;
        int rfChanged;
        int fsChanged;
        unsigned int numSamples;
    } sdrplay_api_StreamCbParamsT;

    typedef void (*sdrplay_api_StreamCallback_t)(short *xi, short *xq, sdrplay_api_StreamCbParamsT *params, unsigned int numSamples, unsigned int reset, void *cbContext);
    typedef void (*sdrplay_api_EventCallback_t)(sdrplay_api_EventT eventId, sdrplay_api_TunerSelectT tuner, sdrplay_api_EventParamsT *params, void *cbContext);

    typedef struct
    {
        sdrplay_api_StreamCallback_t StreamACbFn;
        sdrplay_api_StreamCallback_t StreamBCbFn;
        sdrplay_api_EventCallback_t  EventCbFn;
    } sdrplay_api_CallbackFnsT;

    /************************************/
    /* sdrplay_api.h */
    /************************************/

    typedef void *HANDLE;

    enum
    {
        SDRPLAY_RSP1_ID   = 1,
        SDRPLAY_RSP1A_ID  = 255,
        SDRPLAY_RSP2_ID   = 2,
        SDRPLAY_RSPduo_ID = 3,
        SDRPLAY_RSPdx_ID  = 4,
    };

    typedef enum
    {
        sdrplay_api_Success               = 0,
    } sdrplay_api_ErrT;

    typedef enum
    {
        sdrplay_api_Update_None                        = 0x00000000,
        sdrplay_api_Update_Dev_Fs                      = 0x00000001,
        sdrplay_api_Update_Dev_Ppm                     = 0x00000002,
        sdrplay_api_Update_Dev_SyncUpdate              = 0x00000004,
        sdrplay_api_Update_Dev_ResetFlags              = 0x00000008,
        sdrplay_api_Update_Rsp1a_BiasTControl          = 0x00000010,
        sdrplay_api_Update_Rsp1a_RfNotchControl        = 0x00000020,
        sdrplay_api_Update_Rsp1a_RfDabNotchControl     = 0x00000040,
        sdrplay_api_Update_Rsp2_BiasTControl           = 0x00000080,
        sdrplay_api_Update_Rsp2_AmPortSelect           = 0x00000100,
        sdrplay_api_Update_Rsp2_AntennaControl         = 0x00000200,
        sdrplay_api_Update_Rsp2_RfNotchControl         = 0x00000400,
        sdrplay_api_Update_Rsp2_ExtRefControl          = 0x00000800,
        sdrplay_api_Update_RspDuo_ExtRefControl        = 0x00001000,
        sdrplay_api_Update_Master_Spare_1              = 0x00002000,
        sdrplay_api_Update_Master_Spare_2              = 0x00004000,
        sdrplay_api_Update_Tuner_Gr                    = 0x00008000,
        sdrplay_api_Update_Tuner_GrLimits              = 0x00010000,
        sdrplay_api_Update_Tuner_Frf                   = 0x00020000,
        sdrplay_api_Update_Tuner_BwType                = 0x00040000,
        sdrplay_api_Update_Tuner_IfType                = 0x00080000,
        sdrplay_api_Update_Tuner_DcOffset              = 0x00100000,
        sdrplay_api_Update_Tuner_LoMode                = 0x00200000,
        sdrplay_api_Update_Ctrl_DCoffsetIQimbalance    = 0x00400000,
        sdrplay_api_Update_Ctrl_Decimation             = 0x00800000,
        sdrplay_api_Update_Ctrl_Agc                    = 0x01000000,
        sdrplay_api_Update_Ctrl_AdsbMode               = 0x02000000,
        sdrplay_api_Update_Ctrl_OverloadMsgAck         = 0x04000000,
        sdrplay_api_Update_RspDuo_BiasTControl         = 0x08000000,
        sdrplay_api_Update_RspDuo_AmPortSelect         = 0x10000000,
        sdrplay_api_Update_RspDuo_Tuner1AmNotchControl = 0x20000000,
        sdrplay_api_Update_RspDuo_RfNotchControl       = 0x40000000,
        sdrplay_api_Update_RspDuo_RfDabNotchControl    = 0x80000000,
    } sdrplay_api_ReasonForUpdateT;

    typedef enum
    {
        sdrplay_api_Update_Ext1_None                   = 0x00000000,
        sdrplay_api_Update_RspDx_HdrEnable             = 0x00000001,
        sdrplay_api_Update_RspDx_BiasTControl          = 0x00000002,
        sdrplay_api_Update_RspDx_AntennaControl        = 0x00000004,
        sdrplay_api_Update_RspDx_RfNotchControl        = 0x00000008,
        sdrplay_api_Update_RspDx_RfDabNotchControl     = 0x00000010,
        sdrplay_api_Update_RspDx_HdrBw                 = 0x00000020,
    } sdrplay_api_ReasonForUpdateExtension1T;

    enum { SDRPLAY_MAX_SER_NO_LEN = 64 };

    typedef enum
    {
        sdrplay_api_DbgLvl_Disable       = 0,
        sdrplay_api_DbgLvl_Verbose       = 1,
        sdrplay_api_DbgLvl_Warning       = 2,
        sdrplay_api_DbgLvl_Error         = 3,
        sdrplay_api_DbgLvl_Message       = 4,
    } sdrplay_api_DbgLvl_t;

    typedef struct
    {
        char SerNo[SDRPLAY_MAX_SER_NO_LEN];
        unsigned char hwVer;
        sdrplay_api_TunerSelectT tuner;
        sdrplay_api_RspDuoModeT rspDuoMode;
        double rspDuoSampleFreq;
        HANDLE dev;
    } sdrplay_api_DeviceT;

    typedef struct
    {
        sdrplay_api_DevParamsT       *devParams;
        sdrplay_api_RxChannelParamsT *rxChannelA;
        sdrplay_api_RxChannelParamsT *rxChannelB;
    } sdrplay_api_DeviceParamsT;

    typedef struct
    {
        char file[256];
        char function_[256];
        int  line;
        char message[1024];
    } sdrplay_api_ErrorInfoT;

    sdrplay_api_ErrT sdrplay_api_Open(void);
    sdrplay_api_ErrT sdrplay_api_Close(void);
    sdrplay_api_ErrT sdrplay_api_ApiVersion(float *apiVer);
    sdrplay_api_ErrT sdrplay_api_LockDeviceApi(void);
    sdrplay_api_ErrT sdrplay_api_UnlockDeviceApi(void);
    sdrplay_api_ErrT sdrplay_api_GetDevices(sdrplay_api_DeviceT *devices, unsigned int *numDevs, unsigned int maxDevs);
    sdrplay_api_ErrT sdrplay_api_SelectDevice(sdrplay_api_DeviceT *device);
    sdrplay_api_ErrT sdrplay_api_ReleaseDevice(sdrplay_api_DeviceT *device);
    const char*      sdrplay_api_GetErrorString(sdrplay_api_ErrT err);
    sdrplay_api_ErrorInfoT* sdrplay_api_GetLastError(sdrplay_api_DeviceT *device);
    sdrplay_api_ErrT sdrplay_api_DebugEnable(HANDLE dev, sdrplay_api_DbgLvl_t enable);
    sdrplay_api_ErrT sdrplay_api_GetDeviceParams(HANDLE dev, sdrplay_api_DeviceParamsT **deviceParams);
    sdrplay_api_ErrT sdrplay_api_Init(HANDLE dev, sdrplay_api_CallbackFnsT *callbackFns, void *cbContext);
    sdrplay_api_ErrT sdrplay_api_Uninit(HANDLE dev);
    sdrplay_api_ErrT sdrplay_api_Update(HANDLE dev, sdrplay_api_TunerSelectT tuner, sdrplay_api_ReasonForUpdateT reasonForUpdate, sdrplay_api_ReasonForUpdateExtension1T reasonForUpdateExt1);
]]

function SDRplaySource:initialize()
    -- Check library is available
    if not libsdrplay_api_available then
        error("SDRplaySource: libsdrplay_api not found. Is libsdrplay_api installed?")
    end
end

local function libsdrplay_compute_bandwidth_closest(bandwidth)
    local libsdrplay_bandwidths = {
        ffi.C.sdrplay_api_BW_8_000, ffi.C.sdrplay_api_BW_7_000,
        ffi.C.sdrplay_api_BW_6_000, ffi.C.sdrplay_api_BW_5_000,
        ffi.C.sdrplay_api_BW_1_536, ffi.C.sdrplay_api_BW_0_600,
        ffi.C.sdrplay_api_BW_0_300, ffi.C.sdrplay_api_BW_0_200,
    }

    -- Return closest API bandwidth that is less than or equal to the specified one
    for _, api_bandwidth in ipairs(libsdrplay_bandwidths) do
        if api_bandwidth <= bandwidth/1e3 then
            return api_bandwidth
        end
    end

    -- Default to lowest bandwidth
    return libsdrplay_bandwidths[#libsdrplay_bandwidths]
end

local function libsdrplay_format_error(ret, device)
    if not device then
        return ffi.string(libsdrplay_api.sdrplay_api_GetErrorString(ret))
    end

    local err_str = libsdrplay_api.sdrplay_api_GetErrorString(ret)
    local err_info = libsdrplay_api.sdrplay_api_GetLastError(device)

    if debug.enabled then
        return string.format("%s: %s:%d %s(): %s", ffi.string(err_str), ffi.string(err_info.file), err_info.line, ffi.string(err_info.function_), ffi.string(err_info.message))
    else
        return string.format("%s: %s", ffi.string(err_str), ffi.string(err_info.message))
    end
end

function SDRplaySource:initialize_sdrplay()
    local ret

    -- Open API
    ret = libsdrplay_api.sdrplay_api_Open()
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_Open(): " .. libsdrplay_format_error(ret))
    end

    -- Dump library version
    if debug.enabled then
        local lib_version = ffi.new("float [1]")
        ret = libsdrplay_api.sdrplay_api_ApiVersion(lib_version)
        if ret ~= ffi.C.sdrplay_api_Success then
            error("sdrplay_api_ApiVersion(): " .. libsdrplay_format_error(ret))
        end

        debug.printf("[SDRplaySource] Library version: %.2f\n", lib_version[0])
    end

    -- Lock API to get devices
    ret = libsdrplay_api.sdrplay_api_LockDeviceApi()
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_LockDeviceApi(): " .. libsdrplay_format_error(ret))
    end

    -- Get list of devices
    local devices = ffi.new("sdrplay_api_DeviceT [1]")
    local num_devices = ffi.new("unsigned int [1]")
    ret = libsdrplay_api.sdrplay_api_GetDevices(devices, num_devices, 1)
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_GetDevices(): " .. libsdrplay_format_error(ret))
    end

    -- If there are no devices
    if num_devices[0] == 0 then
        ret = libsdrplay_api.sdrplay_api_UnlockDeviceApi()
        if ret ~= ffi.C.sdrplay_api_Success then
            error("sdrplay_api_UnlockDeviceApi(): " .. libsdrplay_format_error(ret))
        end

        error("SDRplay device not found")
    end

    -- Select first device

    -- --------------------------------------------------------
    -- RSPduo tuner selection.
    --
    -- Tuner 1 50-ohm and Tuner 1 Hi-Z are both Tuner A paths.
    -- Tuner 2 50-ohm is Tuner B and must be selected before
    -- sdrplay_api_SelectDevice().
    -- --------------------------------------------------------
    self.active_tuner = ffi.C.sdrplay_api_Tuner_A
    self.active_tuner_name = "A"

    if devices[0].hwVer == ffi.C.SDRPLAY_RSPduo_ID then
        devices[0].rspDuoMode = ffi.C.sdrplay_api_RspDuoMode_Single_Tuner

        if self.rspduo_input == "tuner2_50ohm" then
            self.active_tuner = ffi.C.sdrplay_api_Tuner_B
            self.active_tuner_name = "B"
        elseif self.rspduo_input == "tuner1_50ohm" or
               self.rspduo_input == "tuner1_hiz" then
            self.active_tuner = ffi.C.sdrplay_api_Tuner_A
            self.active_tuner_name = "A"
        else
            error("SDRplaySource: invalid rspduo_input option: " ..
                  tostring(self.rspduo_input))
        end

        devices[0].tuner = self.active_tuner
        devices[0].rspDuoSampleFreq = 0

        debug.printf("[SDRplaySource] RSPduo mode: Single Tuner, Tuner %s\n",
            self.active_tuner_name)
    end

    ret = libsdrplay_api.sdrplay_api_SelectDevice(devices[0])
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_SelectDevice(): " .. libsdrplay_format_error(ret))
    end

    -- Unlock API
    ret = libsdrplay_api.sdrplay_api_UnlockDeviceApi()
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_UnlockDeviceApi(): " .. libsdrplay_format_error(ret))
    end

    -- Save selected device
    self.device = devices[0]

    if debug.enabled then
        -- Enable debug logging
        ret = libsdrplay_api.sdrplay_api_DebugEnable(self.device.dev, ffi.C.sdrplay_api_DbgLvl_Verbose)
        if ret ~= ffi.C.sdrplay_api_Success then
            error("sdrplay_api_DebugEnable(): " .. libsdrplay_format_error(ret, self.device))
        end

        local hw_id_map = {
            [ffi.C.SDRPLAY_RSP1_ID] = "RSP1", [ffi.C.SDRPLAY_RSP1A_ID] = "RSP1A",
            [ffi.C.SDRPLAY_RSP2_ID] = "RSP2", [ffi.C.SDRPLAY_RSPduo_ID] = "RSPduo",
            [ffi.C.SDRPLAY_RSPdx_ID] = "RSPdx",
        }

        debug.printf("[SDRplaySource] Hardware version: %s\n", hw_id_map[devices[0].hwVer] or "Unknown")
        debug.printf("[SDRplaySource] Serial number:    %s\n", ffi.string(devices[0].SerNo))
    end

    -- Get device parameters
    local device_params = ffi.new("sdrplay_api_DeviceParamsT *[1]")
    ret = libsdrplay_api.sdrplay_api_GetDeviceParams(self.device.dev, device_params)
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_GetDeviceParams(): " .. libsdrplay_format_error(ret, self.device))
    end

    -- Save device parameters for this source instance.
    self.device_params = device_params

    -- Select active RX channel.
    --
    -- Tuner A uses rxChannelA.
    -- Tuner B uses rxChannelB.
    self.active_rx_channel = device_params[0].rxChannelA

    if self.device.hwVer == ffi.C.SDRPLAY_RSPduo_ID and
       self.active_tuner == ffi.C.sdrplay_api_Tuner_B then
        self.active_rx_channel = device_params[0].rxChannelB
    end

    if self.active_rx_channel == nil then
        error("SDRplaySource: active RX channel pointer is nil")
    end

    -- Compute API bandwidth parameter
    local api_bandwidth = self.bandwidth and libsdrplay_compute_bandwidth_closest(self.bandwidth) or libsdrplay_compute_bandwidth_closest(self.rate)

    debug.printf("[SDRplaySource] Frequency: %u Hz, Sample rate: %u Hz\n", self.frequency, self.rate)
    debug.printf("[SDRplaySource] Requested Bandwidth: %u Hz, Actual Bandwidth: %u Hz\n", self.bandwidth or self.rate, api_bandwidth*1e3)

    -- Configure device parameters.
    device_params[0].devParams.fsFreq.fsHz = self.rate

    -- Apply the computed bandwidth.
    --
    -- The stock source computed api_bandwidth above, but the newer
    -- libsdrplay_api path applied bandwidth based on self.rate instead.
    -- This makes the documented bandwidth option control bwType.
    self.active_rx_channel.tunerParams.bwType = api_bandwidth

    self.active_rx_channel.tunerParams.ifType = ffi.C.sdrplay_api_IF_Zero
    self.active_rx_channel.tunerParams.loMode = ffi.C.sdrplay_api_LO_Auto
    self.active_rx_channel.tunerParams.gain.gRdB = self.gain_reduction
    self.active_rx_channel.tunerParams.gain.minGr = ffi.C.sdrplay_api_NORMAL_MIN_GR
    self.active_rx_channel.tunerParams.rfFreq.rfHz = self.frequency

    -- --------------------------------------------------------
    -- RSPduo input selection.
    --
    -- Tuner 1 50-ohm and Tuner 1 Hi-Z are both Tuner A paths.
    -- They are selected through tuner1AmPortSel.
    --
    -- Tuner 2 50-ohm is Tuner B. It is selected before
    -- sdrplay_api_SelectDevice(), not through tuner1AmPortSel.
    -- --------------------------------------------------------
    if self.device.hwVer == ffi.C.SDRPLAY_RSPduo_ID then
        if self.rspduo_input == "tuner1_hiz" then
            self.active_rx_channel.rspDuoTunerParams.tuner1AmPortSel =
                ffi.C.sdrplay_api_RspDuo_AMPORT_1

            debug.printf("[SDRplaySource] RSPduo input: Tuner 1 Hi-Z\n")

        elseif self.rspduo_input == "tuner1_50ohm" then
            self.active_rx_channel.rspDuoTunerParams.tuner1AmPortSel =
                ffi.C.sdrplay_api_RspDuo_AMPORT_2

            debug.printf("[SDRplaySource] RSPduo input: Tuner 1 50 ohm\n")

        elseif self.rspduo_input == "tuner2_50ohm" then
            debug.printf("[SDRplaySource] RSPduo input: Tuner 2 50 ohm\n")

        else
            error("SDRplaySource: invalid rspduo_input option: " ..
                  tostring(self.rspduo_input))
        end

    elseif self.rspduo_input ~= "tuner1_50ohm" then
        error("SDRplaySource: rspduo_input is only valid on RSPduo hardware")
    end

    -- --------------------------------------------------------
    -- Additional SDRplay model-specific startup options.
    --
    -- These settings are applied before sdrplay_api_Init().
    -- They are intentionally hardware-model guarded.
    -- --------------------------------------------------------
    local function bool_byte(value)
        return value and 1 or 0
    end

    local hw = self.device.hwVer

    if hw == ffi.C.SDRPLAY_RSP1_ID then
        -- Original RSP has no model-specific controls exposed here.
        --
        -- If a user explicitly asks for a feature that this model does
        -- not support, fail clearly instead of silently doing nothing.
        if self.bias_t or self.rf_notch or self.dab_notch or
           self.ext_ref_output or self.am_notch or self.rsp2_input or
           self.rspdx_antenna or self.rspdx_hdr_enable or
           self.rspdx_hdr_bandwidth_supplied then
            error("SDRplaySource: requested model-specific option is not supported on RSP1")
        end

    elseif hw == ffi.C.SDRPLAY_RSP1A_ID then
        -- RSP1A model controls.
        device_params[0].devParams.rsp1aParams.rfNotchEnable =
            bool_byte(self.rf_notch)

        device_params[0].devParams.rsp1aParams.rfDabNotchEnable =
            bool_byte(self.dab_notch)

        self.active_rx_channel.rsp1aTunerParams.biasTEnable =
            bool_byte(self.bias_t)

        debug.printf("[SDRplaySource] RSP1A options: bias_t=%s rf_notch=%s dab_notch=%s\n",
            tostring(self.bias_t), tostring(self.rf_notch), tostring(self.dab_notch))

        if self.ext_ref_output or self.am_notch or self.rsp2_input or
           self.rspdx_antenna or self.rspdx_hdr_enable or
           self.rspdx_hdr_bandwidth_supplied then
            error("SDRplaySource: requested option is not supported on RSP1A")
        end

    elseif hw == ffi.C.SDRPLAY_RSP2_ID then
        -- RSP2 input selection.
        --
        -- Keep nil/default behavior unchanged unless rsp2_input is supplied.
        if self.rsp2_input ~= nil then
            if self.rsp2_input == "antenna_a" then
                self.active_rx_channel.rsp2TunerParams.antennaSel =
                    ffi.C.sdrplay_api_Rsp2_ANTENNA_A

            elseif self.rsp2_input == "antenna_b" then
                self.active_rx_channel.rsp2TunerParams.antennaSel =
                    ffi.C.sdrplay_api_Rsp2_ANTENNA_B

            elseif self.rsp2_input == "amport_1" then
                self.active_rx_channel.rsp2TunerParams.amPortSel =
                    ffi.C.sdrplay_api_Rsp2_AMPORT_1

            elseif self.rsp2_input == "amport_2" then
                self.active_rx_channel.rsp2TunerParams.amPortSel =
                    ffi.C.sdrplay_api_Rsp2_AMPORT_2

            else
                error("SDRplaySource: invalid rsp2_input option: " ..
                      tostring(self.rsp2_input))
            end

            debug.printf("[SDRplaySource] RSP2 input: %s\n", self.rsp2_input)
        end

        self.active_rx_channel.rsp2TunerParams.biasTEnable =
            bool_byte(self.bias_t)

        self.active_rx_channel.rsp2TunerParams.rfNotchEnable =
            bool_byte(self.rf_notch)

        device_params[0].devParams.rsp2Params.extRefOutputEn =
            bool_byte(self.ext_ref_output)

        debug.printf("[SDRplaySource] RSP2 options: bias_t=%s rf_notch=%s ext_ref_output=%s\n",
            tostring(self.bias_t), tostring(self.rf_notch), tostring(self.ext_ref_output))

        if self.dab_notch or self.am_notch or self.rspdx_antenna or
           self.rspdx_hdr_enable or self.rspdx_hdr_bandwidth_supplied then
            error("SDRplaySource: requested option is not supported on RSP2")
        end

    elseif hw == ffi.C.SDRPLAY_RSPduo_ID then
        -- RSPduo model controls.
        self.active_rx_channel.rspDuoTunerParams.biasTEnable =
            bool_byte(self.bias_t)

        self.active_rx_channel.rspDuoTunerParams.tuner1AmNotchEnable =
            bool_byte(self.am_notch)

        self.active_rx_channel.rspDuoTunerParams.rfNotchEnable =
            bool_byte(self.rf_notch)

        self.active_rx_channel.rspDuoTunerParams.rfDabNotchEnable =
            bool_byte(self.dab_notch)

        device_params[0].devParams.rspDuoParams.extRefOutputEn =
            bool_byte(self.ext_ref_output)

        debug.printf("[SDRplaySource] RSPduo options: bias_t=%s rf_notch=%s dab_notch=%s am_notch=%s ext_ref_output=%s\n",
            tostring(self.bias_t), tostring(self.rf_notch), tostring(self.dab_notch),
            tostring(self.am_notch), tostring(self.ext_ref_output))

        if self.rsp2_input or self.rspdx_antenna or self.rspdx_hdr_enable or
           self.rspdx_hdr_bandwidth_supplied then
            error("SDRplaySource: requested option is not supported on RSPduo")
        end

    elseif hw == ffi.C.SDRPLAY_RSPdx_ID then
        -- RSPdx antenna selection.
        --
        -- Keep nil/default behavior unchanged unless rspdx_antenna is supplied.
        if self.rspdx_antenna ~= nil then
            if self.rspdx_antenna == "antenna_a" then
                device_params[0].devParams.rspDxParams.antennaSel =
                    ffi.C.sdrplay_api_RspDx_ANTENNA_A

            elseif self.rspdx_antenna == "antenna_b" then
                device_params[0].devParams.rspDxParams.antennaSel =
                    ffi.C.sdrplay_api_RspDx_ANTENNA_B

            elseif self.rspdx_antenna == "antenna_c" then
                device_params[0].devParams.rspDxParams.antennaSel =
                    ffi.C.sdrplay_api_RspDx_ANTENNA_C

            else
                error("SDRplaySource: invalid rspdx_antenna option: " ..
                      tostring(self.rspdx_antenna))
            end

            debug.printf("[SDRplaySource] RSPdx antenna: %s\n", self.rspdx_antenna)
        end

        device_params[0].devParams.rspDxParams.hdrEnable =
            bool_byte(self.rspdx_hdr_enable)

        if self.rspdx_hdr_bandwidth == "0.200" then
            self.active_rx_channel.rspDxTunerParams.hdrBw =
                ffi.C.sdrplay_api_RspDx_HDRMODE_BW_0_200

        elseif self.rspdx_hdr_bandwidth == "0.500" then
            self.active_rx_channel.rspDxTunerParams.hdrBw =
                ffi.C.sdrplay_api_RspDx_HDRMODE_BW_0_500

        elseif self.rspdx_hdr_bandwidth == "1.200" then
            self.active_rx_channel.rspDxTunerParams.hdrBw =
                ffi.C.sdrplay_api_RspDx_HDRMODE_BW_1_200

        elseif self.rspdx_hdr_bandwidth == "1.700" then
            self.active_rx_channel.rspDxTunerParams.hdrBw =
                ffi.C.sdrplay_api_RspDx_HDRMODE_BW_1_700

        else
            error("SDRplaySource: invalid rspdx_hdr_bandwidth option: " ..
                  tostring(self.rspdx_hdr_bandwidth))
        end

        device_params[0].devParams.rspDxParams.biasTEnable =
            bool_byte(self.bias_t)

        device_params[0].devParams.rspDxParams.rfNotchEnable =
            bool_byte(self.rf_notch)

        device_params[0].devParams.rspDxParams.rfDabNotchEnable =
            bool_byte(self.dab_notch)

        debug.printf("[SDRplaySource] RSPdx options: bias_t=%s rf_notch=%s dab_notch=%s hdr_enable=%s hdr_bandwidth=%s\n",
            tostring(self.bias_t), tostring(self.rf_notch), tostring(self.dab_notch),
            tostring(self.rspdx_hdr_enable), tostring(self.rspdx_hdr_bandwidth))

        if self.ext_ref_output or self.am_notch or self.rsp2_input then
            error("SDRplaySource: requested option is not supported on RSPdx")
        end
    end
end

local function stream_callback_factory(...)
    local ffi = require('ffi')

    local radio = require('radio')
    local pipe = require('radio.core.pipe')

    -- Convert fds on stack to Pipe objects
    local output_pipes = {}
    for i, fd in ipairs({...}) do
        output_pipes[i] = pipe.Pipe()
        output_pipes[i]:initialize(radio.types.ComplexFloat32, nil, fd)
    end

    -- Create PipeMux for write multiplexing
    local pipe_mux = pipe.PipeMux({}, {output_pipes})

    -- Create output vector
    local out = radio.types.ComplexFloat32.vector()

    local function stream_callback(xi, xq, params, numSamples, reset, hwRemoved, cbContext)
        -- Resize output vector
        out:resize(numSamples)

        -- Convert raw int16 samples to complex float32 samples
        for i = 0, out.length-1 do
            out.data[i].real = xi[i]*1.0/32767.5
            out.data[i].imag = xq[i]*1.0/32767.5
        end

        -- Write to output pipes
        local eof, eof_pipe = pipe_mux:write({out})
        if eof then
            io.stderr:write("[SDRplaySource] Downstream block terminated unexpectedly.\n")
        end
    end

    return ffi.cast('sdrplay_api_StreamCallback_t', stream_callback)
end

-- ------------------------------------------------------------
-- EXPERIMENTAL RUNTIME-CONTROL HELPERS
-- ------------------------------------------------------------
--
-- These helpers are used only when retune_file and/or stop_file are
-- supplied in the SDRplaySource options table.
--
-- They are deliberately simple:
--   - read a number from a small text file
--   - check whether a stop file exists
--   - sleep briefly between polls
--   - apply runtime RF retunes through sdrplay_api_Update_Tuner_Frf
--
-- This is intentionally a local fork feature, not an upstream-clean
-- LuaRadio block-control API.
local runtime_sleep_cdef_ok = pcall(function()
    ffi.cdef[[ int usleep(unsigned int usec); ]]
end)

local function runtime_sleep(seconds)
    seconds = tonumber(seconds or 0) or 0
    if seconds <= 0 then
        return
    end

    if runtime_sleep_cdef_ok then
        ffi.C.usleep(math.floor(seconds * 1000000))
    else
        -- Fallback. This is less efficient because it starts /bin/sh,
        -- but it keeps the experimental fork usable if usleep cdef fails.
        os.execute("sleep " .. tostring(seconds))
    end
end

local function runtime_file_exists(path)
    if not path then
        return false
    end

    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end

    return false
end

local function runtime_read_number_file(path)
    if not path then
        return nil
    end

    local f = io.open(path, "r")
    if not f then
        return nil
    end

    local line = f:read("*l")
    f:close()

    if not line then
        return nil
    end

    line = tostring(line):gsub("^%s+", ""):gsub("%s+$", "")
    if line == "" then
        return nil
    end

    return tonumber(line)
end

local function runtime_apply_retune(source)
    if not source.retune_file then
        return
    end

    local requested_hz = runtime_read_number_file(source.retune_file)
    if not requested_hz then
        return
    end

    -- Keep the external control file human/simple: it contains the station
    -- or desired tuned frequency. The source adds retune_offset internally
    -- so offset-tuned AM/FM receiver scripts can keep their TunerBlock
    -- offset convention.
    requested_hz = math.floor(requested_hz + 0.5)

    if source.runtime_last_retune_hz == requested_hz then
        return
    end

    local offset_hz = tonumber(source.retune_offset or 0) or 0
    local hardware_center_hz = requested_hz + offset_hz

    source.active_rx_channel.tunerParams.rfFreq.rfHz = hardware_center_hz

    local ret = libsdrplay_api.sdrplay_api_Update(
        source.device.dev,
        source.active_tuner,
        ffi.C.sdrplay_api_Update_Tuner_Frf,
        ffi.C.sdrplay_api_Update_Ext1_None
    )

    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_Update(Tuner_Frf): " ..
              libsdrplay_format_error(ret, source.device))
    end

    source.runtime_last_retune_hz = requested_hz

    io.stderr:write(string.format(
        "[SDRplaySource] runtime retune: requested=%u Hz offset=%d Hz center=%u Hz\n",
        requested_hz,
        offset_hz,
        hardware_center_hz
    ))
end

local function event_callback_factory()
    local ffi = require('ffi')
    local radio = require('radio')

    local function event_callback(eventId, tuner, params, cbContext)
        -- Do nothing for now
    end

    return ffi.cast('sdrplay_api_EventCallback_t', event_callback)
end

function SDRplaySource:run()
    local ret

    -- Initialize the SDRplay in our own running process
    self:initialize_sdrplay()

    -- Create pipe mux for control socket
    local pipe_mux = pipe.PipeMux({}, {}, self.control_socket)

    -- Prepare callbacks
    local stream_callback, stream_callback_state = async.callback(stream_callback_factory, unpack(self.outputs[1]:filenos()))
    local event_callback, event_callback_state = async.callback(event_callback_factory)
    local callback_fns = ffi.new("sdrplay_api_CallbackFnsT")
    -- Stream callback assignment.
    --
    -- For most SDRplay devices, Stream A is sufficient.
    --
    -- For RSPduo single-tuner operation, especially Tuner B,
    -- register both Stream A and Stream B callbacks and feed
    -- either one into the same LuaRadio output pipe.
    if self.device.hwVer == ffi.C.SDRPLAY_RSPduo_ID then
        callback_fns.StreamACbFn = stream_callback
        callback_fns.StreamBCbFn = stream_callback

        debug.printf("[SDRplaySource] using Stream A/B callbacks, active tuner %s\n",
            self.active_tuner_name or "?")
    else
        callback_fns.StreamACbFn = stream_callback
    end

    callback_fns.EventCbFn = event_callback

    -- Start stream
    ret = libsdrplay_api.sdrplay_api_Init(self.device.dev, callback_fns, nil)
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_Init(): " .. libsdrplay_format_error(ret, self.device))
    end

    -- Re-apply RSPduo Tuner 1 AM-port selection after Init().
    --
    -- On real RSPduo hardware, applying tuner1AmPortSel before Init()
    -- was not sufficient to make Hi-Z selection reliable.
    --
    -- Only do this for Tuner A. Tuner B does not use tuner1AmPortSel.
    if self.device.hwVer == ffi.C.SDRPLAY_RSPduo_ID and
       self.active_tuner == ffi.C.sdrplay_api_Tuner_A then
        ret = libsdrplay_api.sdrplay_api_Update(
            self.device.dev,
            self.active_tuner,
            ffi.C.sdrplay_api_Update_RspDuo_AmPortSelect,
            ffi.C.sdrplay_api_Update_Ext1_None
        )

        if ret ~= ffi.C.sdrplay_api_Success then
            error("sdrplay_api_Update(RspDuo_AmPortSelect): " ..
                  libsdrplay_format_error(ret, self.device))
        end

        debug.printf("[SDRplaySource] RSPduo input update applied after Init()\n")
    end

    -- Wait for shutdown.
    --
    -- Normal upstream-style behavior:
    --   If no runtime control files are configured, keep LuaRadio's normal
    --   control-socket shutdown path.
    --
    -- Experimental runtime-control behavior:
    --   If retune_file and/or stop_file are configured, poll those files
    --   directly. This lets a simple Qt/control-head process retune the
    --   SDRplaySource by writing a frequency to /tmp/rspduo_freq_hz and
    --   request a softer shutdown by touching /tmp/rspduo_stop.
    if self.retune_file or self.stop_file then
        io.stderr:write("[SDRplaySource] experimental runtime file control enabled\n")

        if self.retune_file then
            io.stderr:write("[SDRplaySource] retune_file=" .. tostring(self.retune_file) .. "\n")
        end

        if self.stop_file then
            io.stderr:write("[SDRplaySource] stop_file=" .. tostring(self.stop_file) .. "\n")

            -- Remove stale stop-file from a previous run. Otherwise the
            -- source would start and immediately stop.
            os.remove(self.stop_file)
        end

        while true do
            if self.stop_file and runtime_file_exists(self.stop_file) then
                io.stderr:write("[SDRplaySource] stop file detected; shutting down\n")
                os.remove(self.stop_file)
                break
            end

            runtime_apply_retune(self)
            runtime_sleep(self.runtime_poll_interval)
        end
    else
        -- Wait for shutdown from control socket
        while true do
            -- Read control socket
            local _, _, shutdown = pipe_mux:read()
            if shutdown then
                break
            end
        end
    end

    -- Stop stream
    ret = libsdrplay_api.sdrplay_api_Uninit(self.device.dev)
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_Uninit(): " .. libsdrplay_format_error(ret, self.device))
    end

    -- Release device
    -- Release the SDRplay device.
    --
    -- Experimental runtime-control note:
    --   With file-driven soft-stop, the SDRplay service can occasionally
    --   time out during ReleaseDevice() even though the stream has already
    --   been stopped and the program is shutting down. Treat that as a
    --   shutdown warning instead of a hard LuaRadio block crash.
    local release_ok = false
    
    for release_attempt = 1, 3 do
        ret = libsdrplay_api.sdrplay_api_ReleaseDevice(self.device.dev)
    
        if ret == ffi.C.sdrplay_api_Success then
            release_ok = true
            break
        end
    
        io.stderr:write(string.format(
            "[SDRplaySource] ReleaseDevice attempt %d failed: %s\n",
            release_attempt,
            libsdrplay_format_error(ret, self.device)
        ))
    
        runtime_sleep(0.25)
    end
    
    if not release_ok then
        io.stderr:write(
            "[SDRplaySource] WARNING: ReleaseDevice did not respond cleanly; continuing shutdown anyway\n"
        )
    end

    -- Close API
    ret = libsdrplay_api.sdrplay_api_Close()
    if ret ~= ffi.C.sdrplay_api_Success then
        error("sdrplay_api_Close(): " .. libsdrplay_format_error(ret))
    end
end

else

ffi.cdef[[
    typedef enum {
        mir_sdr_Success            = 0,
        mir_sdr_Fail               = 1,
        mir_sdr_InvalidParam       = 2,
        mir_sdr_OutOfRange         = 3,
        mir_sdr_GainUpdateError    = 4,
        mir_sdr_RfUpdateError      = 5,
        mir_sdr_FsUpdateError      = 6,
        mir_sdr_HwError            = 7,
        mir_sdr_AliasingError      = 8,
        mir_sdr_AlreadyInitialised = 9,
        mir_sdr_NotInitialised     = 10,
        mir_sdr_NotEnabled         = 11,
        mir_sdr_HwVerError         = 12,
        mir_sdr_OutOfMemError      = 13,
        mir_sdr_HwRemoved          = 14
    } mir_sdr_ErrT;

    typedef enum {
        mir_sdr_BW_Undefined = 0,
        mir_sdr_BW_0_200     = 200,
        mir_sdr_BW_0_300     = 300,
        mir_sdr_BW_0_600     = 600,
        mir_sdr_BW_1_536     = 1536,
        mir_sdr_BW_5_000     = 5000,
        mir_sdr_BW_6_000     = 6000,
        mir_sdr_BW_7_000     = 7000,
        mir_sdr_BW_8_000     = 8000
    } mir_sdr_Bw_MHzT;

    typedef enum {
        mir_sdr_IF_Undefined = -1,
        mir_sdr_IF_Zero      = 0,
        mir_sdr_IF_0_450     = 450,
        mir_sdr_IF_1_620     = 1620,
        mir_sdr_IF_2_048     = 2048
    } mir_sdr_If_kHzT;

    typedef enum {
        mir_sdr_LO_Undefined = 0,
        mir_sdr_LO_Auto      = 1,
        mir_sdr_LO_120MHz    = 2,
        mir_sdr_LO_144MHz    = 3,
        mir_sdr_LO_168MHz    = 4
    } mir_sdr_LoModeT;

    typedef enum {
        mir_sdr_USE_SET_GR          = 0,
        mir_sdr_USE_SET_GR_ALT_MODE = 1,
        mir_sdr_USE_RSP_SET_GR      = 2
    } mir_sdr_SetGrModeT;

    typedef void (*mir_sdr_StreamCallback_t)(short *xi, short *xq, unsigned int firstSampleNum, int grChanged, int rfChanged, int fsChanged, unsigned int numSamples, unsigned int reset, unsigned int hwRemoved, void *cbContext);
    typedef void (*mir_sdr_GainChangeCallback_t)(unsigned int gRdB, unsigned int lnaGRdB, void *cbContext);

    mir_sdr_ErrT mir_sdr_ApiVersion(float *version);
    mir_sdr_ErrT mir_sdr_DebugEnable(unsigned int enable);

    mir_sdr_ErrT mir_sdr_StreamInit(int *gRdB, double fsMHz, double rfMHz, mir_sdr_Bw_MHzT bwType, mir_sdr_If_kHzT ifType, int LNAstate, int *gRdBsystem, mir_sdr_SetGrModeT setGrMode, int *samplesPerPacket, mir_sdr_StreamCallback_t StreamCbFn, mir_sdr_GainChangeCallback_t GainChangeCbFn, void *cbContext);
    mir_sdr_ErrT mir_sdr_StreamUninit(void);
]]

function SDRplaySource:initialize()
    -- Check library is available
    if not libmirsdrapi_rsp_available then
        error("SDRplaySource: libmirsdrapi-rsp not found. Is libmirsdrapi-rsp installed?")
    end
end

local function libmirsdrapi_strerror(code)
    local libmirsdrapi_error_strings = {
        [ffi.C.mir_sdr_Success] = "Success",
        [ffi.C.mir_sdr_Fail] = "Fail",
        [ffi.C.mir_sdr_InvalidParam] = "Invalid parameter",
        [ffi.C.mir_sdr_OutOfRange] = "Out of range",
        [ffi.C.mir_sdr_GainUpdateError] = "Gain update error",
        [ffi.C.mir_sdr_RfUpdateError] = "RF frequency update error",
        [ffi.C.mir_sdr_FsUpdateError] = "Sample rate update error",
        [ffi.C.mir_sdr_HwError] = "Hardware error",
        [ffi.C.mir_sdr_AliasingError] = "Aliasing error",
        [ffi.C.mir_sdr_AlreadyInitialised] = "Already initialised",
        [ffi.C.mir_sdr_NotInitialised] = "Not initialised",
        [ffi.C.mir_sdr_NotEnabled] = "Not enabled",
        [ffi.C.mir_sdr_HwVerError] = "Hardware version error",
        [ffi.C.mir_sdr_OutOfMemError] = "Out of memory error",
        [ffi.C.mir_sdr_HwRemoved] = "Hardware removed",
    }
    return libmirsdrapi_error_strings[tonumber(code)] or "Unknown"
end

local function libmirsdrapi_compute_bandwidth_closest(bandwidth)
    local libmirsdrapi_bandwidths = {
        ffi.C.mir_sdr_BW_8_000, ffi.C.mir_sdr_BW_7_000,
        ffi.C.mir_sdr_BW_6_000, ffi.C.mir_sdr_BW_5_000,
        ffi.C.mir_sdr_BW_1_536, ffi.C.mir_sdr_BW_0_600,
        ffi.C.mir_sdr_BW_0_300, ffi.C.mir_sdr_BW_0_200,
    }

    -- Return closest API bandwidth that is less than or equal to the specified one
    for _, api_bandwidth in ipairs(libmirsdrapi_bandwidths) do
        if api_bandwidth <= bandwidth/1e3 then
            return api_bandwidth
        end
    end

    -- Default to lowest bandwidth
    return libmirsdrapi_bandwidths[#libmirsdrapi_bandwidths]
end

local function stream_callback_factory(...)
    local ffi = require('ffi')

    local radio = require('radio')
    local pipe = require('radio.core.pipe')

    -- Convert fds on stack to Pipe objects
    local output_pipes = {}
    for i, fd in ipairs({...}) do
        output_pipes[i] = pipe.Pipe()
        output_pipes[i]:initialize(radio.types.ComplexFloat32, nil, fd)
    end

    -- Create PipeMux for write multiplexing
    local pipe_mux = pipe.PipeMux({}, {output_pipes})

    -- Create output vector
    local out = radio.types.ComplexFloat32.vector()

    local function stream_callback(xi, xq, firstSampleNum, grChanged, rfChanged, fsChanged, numSamples, reset, hwRemoved, cbContext)
        -- Resize output vector
        out:resize(numSamples)

        -- Convert raw int16 samples to complex float32 samples
        for i = 0, out.length-1 do
            out.data[i].real = xi[i]*1.0/32767.5
            out.data[i].imag = xq[i]*1.0/32767.5
        end

        -- Write to output pipes
        local eof, eof_pipe = pipe_mux:write({out})
        if eof then
            io.stderr:write("[SDRplaySource] Downstream block terminated unexpectedly.\n")
        end
    end

    return ffi.cast('mir_sdr_StreamCallback_t', stream_callback)
end

local function gain_change_callback_factory(a)
    local ffi = require('ffi')
    local radio = require('radio')

    local function gain_change_callback(gRdb, lnaGRdb, cbContext)
        -- Do nothing for now
    end

    return ffi.cast('mir_sdr_GainChangeCallback_t', gain_change_callback)
end

function SDRplaySource:run()
    local ret

    -- Dump version info
    if debug.enabled then
        -- Look up library version
        local lib_version = ffi.new("float [1]")
        ret = libmirsdrapi_rsp.mir_sdr_ApiVersion(lib_version)
        if ret ~= ffi.C.mir_sdr_Success then
            error("mir_sdr_ApiVersion(): " .. libmirsdrapi_strerror(ret))
        end

        -- Enable debug
        ret = libmirsdrapi_rsp.mir_sdr_DebugEnable(1)
        if ret ~= ffi.C.mir_sdr_Success then
            error("mir_sdr_DebugEnable(): " .. libmirsdrapi_strerror(ret))
        end

        debug.printf("[SDRplaySource] Library version: %.2f\n", lib_version[0])
    end

    -- Compute API bandwidth parameter
    local api_bandwidth = self.bandwidth and libmirsdrapi_compute_bandwidth_closest(self.bandwidth) or libmirsdrapi_compute_bandwidth_closest(self.rate)

    debug.printf("[SDRplaySource] Frequency: %u Hz, Sample rate: %u Hz\n", self.frequency, self.rate)
    debug.printf("[SDRplaySource] Requested Bandwidth: %u Hz, Actual Bandwidth: %u Hz\n", self.bandwidth or self.rate, api_bandwidth*1e3)

    -- Create pipe mux for control socket
    local pipe_mux = pipe.PipeMux({}, {}, self.control_socket)

    -- Initialize device and start receiving
    local stream_callback, stream_callback_state = async.callback(stream_callback_factory, unpack(self.outputs[1]:filenos()))
    local gain_change_callback, gain_change_callback_state = async.callback(gain_change_callback_factory)
    local samples_per_packet = ffi.new("int [1]")
    local gain_reduction = ffi.new("int [1]", self.gain_reduction)
    local gain_reduction_system = ffi.new("int [1]")
    ret = libmirsdrapi_rsp.mir_sdr_StreamInit(gain_reduction, self.rate/1e6, self.frequency/1e6, api_bandwidth, ffi.C.mir_sdr_IF_Zero, 0, gain_reduction_system, ffi.C.mir_sdr_USE_SET_GR, samples_per_packet, stream_callback, gain_change_callback, nil)
    if ret ~= ffi.C.mir_sdr_Success then
        error("mir_sdr_Init(): " .. libmirsdrapi_strerror(ret))
    end

    -- Wait for shutdown from control socket
    while true do
        -- Read control socket
        local _, _, shutdown = pipe_mux:read()
        if shutdown then
            break
        end
    end

    -- Stop stream
    ret = libmirsdrapi_rsp.mir_sdr_StreamUninit()
    if ret ~= 0 then
        error("mir_sdr_Init(): " .. libmirsdrapi_strerror(ret))
    end
end

end

return SDRplaySource
