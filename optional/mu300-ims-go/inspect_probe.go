package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/damonto/ims-go/swu/ike"
	"math/big"
	"net"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// RFC 2409 and RFC 3526 MODP group constants, as in ims-go/swu/tunnel.
// The diagnostic ends at SA_INIT, before any SIM or IMS authentication.
var probeMODP = map[int]string{
	2:  "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF",
	5:  "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA237327FFFFFFFFFFFFFFFF",
	14: "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF",
	15: "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF",
	16: "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D788719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8DBBBC2DB04DE8EF92E8EFC141FBECAA6287C59474E6BC05D99B2964FA090C3A2233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA993B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF",
}

func probePublic(group int) ([]byte, error) {
	if p, ok := new(big.Int).SetString(probeMODP[group], 16); ok {
		exponent := make([]byte, 48)
		rand.Read(exponent)
		return new(big.Int).Exp(big.NewInt(2), new(big.Int).SetBytes(exponent), p).FillBytes(make([]byte, p.BitLen()/8)), nil
	}
	curve := map[int]ecdh.Curve{19: ecdh.P256(), 20: ecdh.P384(), 21: ecdh.P521()}[group]
	if curve == nil {
		return nil, errors.New("DH 组不支持")
	}
	key, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return key.PublicKey().Bytes()[1:], nil
}
func probePacket(group int, pub []byte, port int) ([]byte, uint64, error) {
	b := make([]byte, 40)
	rand.Read(b)
	spi := binary.BigEndian.Uint64(b)
	dh := uint16(group)
	transforms := []ike.Transform{
		{TransformType: 1, ID: 12, Attributes: []ike.Attribute{ike.NewTVAttribute(14, 128)}},
		{TransformType: 1, ID: 12, Attributes: []ike.Attribute{ike.NewTVAttribute(14, 256)}},
		{TransformType: 2, ID: 5}, {TransformType: 2, ID: 2}, {TransformType: 3, ID: 12}, {TransformType: 3, ID: 2}, {TransformType: 4, ID: dh},
	}
	pkt := ike.Packet{Header: ike.Header{InitiatorSPI: spi, Version: 0x20, ExchangeType: 34, Flags: 8}, Payloads: []ike.Payload{
		&ike.SecurityAssociationPayload{Proposals: []ike.Proposal{{Number: 1, ProtocolID: 1, Transforms: transforms}}},
		&ike.KeyExchangePayload{DHGroup: dh, Data: pub}, &ike.NoncePayload{Data: b[8:]},
	}}
	raw, err := pkt.MarshalBinary()
	if port == 4500 {
		raw = append(make([]byte, 4), raw...)
	}
	return raw, spi, err
}

func probeReply(raw []byte, spi uint64, port int, result map[string]any) bool {
	if port == 4500 && bytes.HasPrefix(raw, []byte{0, 0, 0, 0}) {
		raw = raw[4:]
	}
	var packet ike.Packet
	if packet.UnmarshalBinary(raw) != nil || packet.Header.InitiatorSPI != spi || packet.Header.ExchangeType != 34 || packet.Header.Flags&0x20 == 0 {
		return false
	}
	result["status"], result["ok"], result["detail"] = "reply", true, "收到 IKE_SA_INIT 响应"
	for _, v := range packet.Payloads {
		switch p := v.(type) {
		case *ike.NotifyPayload:
			if p.NotifyType < 16384 {
				result["status"], result["detail"] = "notify", fmt.Sprintf("运营商返回 IKE 通知 %d", p.NotifyType)
				if p.NotifyType == 17 && len(p.Data) == 2 {
					result["suggested_dh"] = binary.BigEndian.Uint16(p.Data)
				}
			}
		case *ike.SecurityAssociationPayload:
			if len(p.Proposals) > 0 {
				result["selected_proposal"] = p.Proposals[0].Number
			}
		}
	}
	return true
}

func probeRoute(u *u30Underlay, ip string, port, group int, pub []byte, timeout time.Duration, result map[string]any) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	wire, spi, err := probePacket(group, pub, port)
	if err != nil {
		return
	}
	conn, err := u.DialContext(ctx, "udp", net.JoinHostPort(ip, strconv.Itoa(port)))
	if err != nil {
		result["status"], result["detail"] = "route_error", "无法建立传输通道"
		return
	}
	defer conn.Close()
	deadline, _ := ctx.Deadline()
	_ = conn.SetDeadline(deadline)
	start := time.Now()
	if _, err = conn.Write(wire); err != nil {
		result["status"], result["detail"] = "send_error", "无法发送探活请求"
		return
	}
	data := make([]byte, 8192)
	n, err := conn.Read(data)
	if err != nil {
		return
	}
	result["reply_len"], result["rtt_ms"] = n, float64(time.Since(start).Microseconds()/100)/10
	if !probeReply(data[:n], spi, port, result) {
		result["status"], result["detail"] = "unexpected", "响应无法与请求匹配"
	}
}

func probeCarrier(in inspection) map[string]any {
	invalid := map[string]any{"ok": 0, "error": "ePDG 探活参数无效"}
	if len(in.Host) == 0 || len(in.Host) > 253 || len(in.Modes) > 3 || len(in.Modes) == 0 || len(in.Ports) == 0 || len(in.Ports) > 4 || in.Timeout <= 0 || in.Timeout > 30 {
		return invalid
	}
	for _, port := range in.Ports {
		if port <= 0 || port > 65535 {
			return invalid
		}
	}
	for _, mode := range in.Modes {
		if !slices.Contains([]string{"default", "direct", "socks5"}, mode) {
			return invalid
		}
	}
	pub, err := probePublic(in.Group)
	if err != nil {
		return invalid
	}
	cfg := defaultRuntimeConfig()
	if raw, err := os.ReadFile(envOr("MU300_VOWIFI_CONF", "/etc/mu300/vowifi.json")); err == nil {
		if json.Unmarshal(raw, &cfg) != nil {
			return map[string]any{"ok": 0, "error": "读取配置文件失败"}
		}
	}
	cfg.IPFamily = in.Family
	timeout := time.Duration(in.Timeout * float64(time.Second))
	var results []map[string]any
	out := map[string]any{"ok": 1, "host": in.Host, "summary": "未收到有效回复，请检查运营商域名、UDP 路由或代理", "any_replied": false}
	for _, mode := range in.Modes {
		cfg.RouteMode = mode
		u := sessionUnderlay(cfg)
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		ips, err := u.LookupNetIP(ctx, "ip", strings.Trim(in.Host, "[]"))
		cancel()
		for _, port := range in.Ports {
			result := map[string]any{"ok": false, "route_mode": mode, "port": port, "status": "timeout", "rtt_ms": nil, "detail": "未收到响应"}
			if err != nil || len(ips) == 0 {
				result["status"], result["detail"] = "dns_error", "域名解析失败"
			} else {
				ip := ips[0].String()
				result["resolved_ip"] = ip
				probeRoute(u, ip, port, in.Group, pub, timeout, result)
				if result["ok"] == true && out["best_route"] == nil {
					out["best_route"], out["any_replied"], out["summary"] = result, true, fmt.Sprintf("已收到 ePDG 回复（%s，UDP %d），仍需完成 IMS 注册", mode, port)
				}
			}
			results = append(results, result)
		}
	}
	out["results"] = results
	return out
}
