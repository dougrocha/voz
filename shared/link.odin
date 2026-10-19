package shared

import "../dsp"

// ---------------------------------------------------------------------------
// Link: the block the core shares with an out-of-process settings frontend (PLAN §14).
// The core keeps its Meters and Param_Exchange inside it, so the audio thread is unchanged.
// The header lets a foreign frontend (C#) check its mirrors before touching anything.
// ---------------------------------------------------------------------------

LINK_NAME    :: "Local\\voz.link"
LINK_MAGIC   :: u32(0x6B6E_6C76) // "vlnk" little-endian
LINK_VERSION :: u32(1)

Link :: struct {
	magic:           u32,
	version:         u32,
	size:            u32,
	meters_offset:   u32,
	meters_size:     u32,
	exchange_offset: u32,
	params_size:     u32,
	core_pid:        u32,
	meters:          Meters,
	exchange:        Param_Exchange,
}

// Fills the header and the exchange. Call before the audio device starts.
link_init :: proc(l: ^Link, initial: dsp.Params, pid: u32) {
	l.meters = {}
	exchange_init(&l.exchange, initial)
	l.size            = size_of(Link)
	l.meters_offset   = u32(offset_of(Link, meters))
	l.meters_size     = size_of(Meters)
	l.exchange_offset = u32(offset_of(Link, exchange))
	l.params_size     = size_of(dsp.Params)
	l.core_pid        = pid
	l.version         = LINK_VERSION
	l.magic           = LINK_MAGIC // last: a frontend that sees the magic sees a complete header
}
