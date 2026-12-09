/** payload for the bootloader to load; proves the hand-off worked
 *
 *  The same source is built twice, linked for SRAM and for QSPI.  It tells
 *  the two apart at run time by where it finds itself executing, so that the
 *  LED shows which hand-off path the bootloader actually took.
 */
#include "daisy_seed.h"

using namespace daisy;

DaisySeed hardware;

// for the host to read over SWD (address from the map file): a signature
// that says we got here, and a count that says we are still going
volatile uint32_t g_nPayloadSignature;
volatile uint32_t g_nPayloadBeats;

static constexpr uint32_t kSignatureSram = 0x5352414Du;     // 'SRAM'
static constexpr uint32_t kSignatureQspi = 0x51535049u;     // 'QSPI'
static constexpr uint32_t kQspiBase      = 0x90000000u;


int main()
{
    hardware.Init();

    // QSPI is the only place we can be that is up at 0x9xxxxxxx
    const bool bInQspi = ( (uint32_t)&main >= kQspiBase );
    g_nPayloadSignature = bInQspi ? kSignatureQspi : kSignatureSram;

    // one blink per beat from SRAM, two from QSPI
    const uint32_t nBlinks = bInQspi ? 2u : 1u;
    while(true)
    {
        for ( uint32_t i = 0u; i < nBlinks; ++i )
        {
            hardware.SetLed(true);
            hardware.DelayMs(100);
            hardware.SetLed(false);
            hardware.DelayMs(150);
        }
        hardware.DelayMs(750);
        g_nPayloadBeats = g_nPayloadBeats + 1u;
    }
}
