#ifndef C_WRAPPER_H
#define C_WRAPPER_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void* PragueCCHandle;

// Constructor and Destructor
PragueCCHandle PragueCC_New();
void PragueCC_Delete(PragueCCHandle h);

// Time
int32_t PragueCC_Now(PragueCCHandle h);

// Core CC Methods
void PragueCC_GetCCInfo(PragueCCHandle h, uint64_t* pacing_rate, int32_t* packet_window, int32_t* packet_burst, uint64_t* packet_size);
void PragueCC_GetTimeInfo(PragueCCHandle h, int32_t* timestamp, int32_t* echoed_timestamp, uint8_t* snd_ecn);
void PragueCC_RFC8888Received(PragueCCHandle h, size_t num_rtt, int32_t* pkts_rtt);
void PragueCC_PacketReceived(PragueCCHandle h, int32_t timestamp, int32_t echoed_timestamp);
void PragueCC_ACKReceived(PragueCCHandle h, int32_t packets_received, int32_t packets_CE, int32_t packets_lost, int32_t packets_sent, bool error_L4S, int32_t* inflight);
void PragueCC_ResetCCInfo(PragueCCHandle h);

// Debug: Get internal state for logging
typedef struct PragueDebugState {
    // RTT info
    int32_t rtt;
    int32_t rtt_min;
    int32_t srtt;
    int32_t vrtt;
    // Counters
    int32_t packets_received;
    int32_t packets_CE;
    int32_t packets_lost;
    int32_t packets_sent;
    int32_t inflight;
    // CC state
    int32_t cc_state;       // cs_tp enum
    int32_t cca_mode;       // cca_tp enum
    int32_t rtts_to_growth;
    int64_t alpha;
    uint64_t pacing_rate;
    uint64_t fractional_window;
    int32_t packet_window;
    int32_t packet_burst;
    uint64_t packet_size;
} PragueDebugState;

void PragueCC_GetDebugState(PragueCCHandle h, PragueDebugState* state);

// Set maximum rate limit (for encoder/app-limited scenarios)
void PragueCC_SetMaxRate(PragueCCHandle h, uint64_t max_rate);

// Set initial pacing rate (to shorten slow-start on fast links)
void PragueCC_SetInitialRate(PragueCCHandle h, uint64_t init_rate);

#ifdef __cplusplus
}
#endif

#endif // C_WRAPPER_H
