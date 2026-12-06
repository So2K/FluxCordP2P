#pragma once
#include <opus/opus.h>

// opus_*_ctl are variadic macros, which Swift cannot call: wrap the ones we need.
static inline int fc_opus_enc_setup(OpusEncoder* e, opus_int32 bitrate) {
    int r = opus_encoder_ctl(e, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(e, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(e, OPUS_SET_PACKET_LOSS_PERC(10));
    opus_encoder_ctl(e, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    return r;
}
