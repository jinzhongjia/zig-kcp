// Accessors for ikcpcb fields the conformance test needs, so the Zig side
// can treat the control block as opaque.
#include "ikcp.h"

IUINT32 shim_xmit(const ikcpcb *kcp) { return kcp->xmit; }
void shim_set_stream(ikcpcb *kcp, int stream) { kcp->stream = stream; }
