package main

import (
	"errors"
	"strconv"
	"strings"

	voice "github.com/damonto/ims-go/ims/voice"
	"github.com/damonto/ims-go/ims/voice/codec/amr/amrnb"
	"github.com/damonto/ims-go/ims/voice/codec/amr/amrwb"
	"github.com/damonto/ims-go/ims/voice/codec/pcmu"
)

// A codec pair belongs to one dialog. RX and TX each have one owner.
type audioCodec struct {
	media voice.NegotiatedMedia
	rate  int
	nb    *amrnb.Decoder
	wb    *amrwb.Decoder
	nbe   *amrnb.Encoder
	wbe   *amrwb.Encoder
	ssrc  uint32
	last  uint16
	seen  bool
}

func negotiatedMode(set string, preferred, highest int) (int, error) {
	if strings.TrimSpace(set) == "" {
		return preferred, nil
	}
	chosen := -1
	for _, s := range strings.Split(set, ",") {
		v, err := strconv.Atoi(strings.TrimSpace(s))
		if err != nil || v < 0 || v > highest {
			return 0, errors.New("invalid AMR mode-set")
		}
		if v == preferred {
			return v, nil
		}
		chosen = max(chosen, v)
	}
	return chosen, nil
}

func newAudioCodec(media voice.NegotiatedMedia) (*audioCodec, error) {
	c := &audioCodec{media: media, rate: 8000}
	var err error
	switch media.Codec {
	case voice.CodecPCMU:
	case voice.CodecAMR:
		mode, e := negotiatedMode(media.ModeSet, 7, 7)
		if e != nil {
			return nil, e
		}
		c.nb = amrnb.NewDecoder()
		c.nbe, err = amrnb.NewEncoder(amrnb.Config{Mode: amrnb.Mode(mode)})
	case voice.CodecAMRWB:
		mode, e := negotiatedMode(media.ModeSet, 2, 8)
		if e != nil {
			return nil, e
		}
		c.rate = 16000
		c.wb = amrwb.NewDecoder()
		c.wbe, err = amrwb.NewEncoder(amrwb.Config{Mode: amrwb.Mode(mode)})
	default:
		return nil, errors.New("unsupported audio format")
	}
	return c, err
}

func (c *audioCodec) decode(raw []byte) ([]int16, error) {
	var pkt voice.RTPPacket
	if err := pkt.UnmarshalBinary(raw); err != nil {
		return nil, err
	}
	if pkt.PayloadType != c.media.PayloadType || (c.seen && pkt.SSRC == c.ssrc && int16(pkt.SequenceNumber-c.last) <= 0) {
		return nil, nil
	}
	if len(pkt.Payload) > 4096 {
		return nil, errors.New("oversized audio packet")
	}
	var pcm []int16
	if c.media.Codec == voice.CodecPCMU {
		pcm = pcmu.AppendDecode(nil, pkt.Payload)
	} else {
		p, err := (voice.AMRPayloadCodec{Media: c.media}).Unmarshal(pkt.Payload)
		if err != nil {
			return nil, err
		}
		if len(p.Frames) > 12 {
			return nil, errors.New("too many AMR frames")
		}
		for _, f := range p.Frames {
			var samples []int16
			if c.nb != nil {
				samples, err = c.nb.Decode(nil, amrnb.Frame{Mode: amrnb.Mode(f.FrameType), Quality: f.Quality, Data: f.Data})
			} else {
				samples, err = c.wb.Decode(nil, amrwb.Frame{Mode: amrwb.Mode(f.FrameType), Quality: f.Quality, Data: f.Data})
			}
			if err != nil {
				return nil, err
			}
			pcm = append(pcm, samples...)
		}
	}
	c.last, c.ssrc, c.seen = pkt.SequenceNumber, pkt.SSRC, true
	return pcm, nil
}

func (c *audioCodec) encode(pcm []int16) ([]byte, error) {
	if len(pcm) != c.rate/50 {
		return nil, errors.New("expected 20ms PCM")
	}
	if c.media.Codec == voice.CodecPCMU {
		return pcmu.AppendEncode(nil, pcm), nil
	}
	var frame voice.AMRFrame
	if c.nbe != nil {
		f, e := c.nbe.Encode(nil, pcm)
		if e != nil {
			return nil, e
		}
		frame = voice.AMRFrame{FrameType: int(f.Mode), Quality: f.Quality, Data: f.Data}
	} else {
		f, e := c.wbe.Encode(nil, pcm)
		if e != nil {
			return nil, e
		}
		frame = voice.AMRFrame{FrameType: int(f.Mode), Quality: f.Quality, Data: f.Data}
	}
	return (voice.AMRPayloadCodec{Media: c.media}).Marshal(voice.AMRPayload{CMR: 15, Frames: []voice.AMRFrame{frame}})
}
