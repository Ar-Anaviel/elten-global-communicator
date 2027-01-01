// SPDX-License-Identifier: AGPL-3.0-or-later
package libhermes

import (
	"bytes"
	"context"
	"errors"
	"maps"
	"slices"
	"strconv"

	"github.com/apache/thrift/lib/go/thrift"
)

// Multiway (RP signalling) uses a compact Thrift envelope. Its binary field
// contains two consecutive structs: a header and a union of message bodies.
// Keep media descriptions and key envelopes off the JSON pipe.
const maxRPFrame = 256 << 10

var errRPFrame = errors.New("invalid call signalling frame")

type rpFields map[int16]any
type rpMap map[string]any

func wipeRP(value any) {
	switch v := value.(type) {
	case []byte:
		clear(v)
	case []any:
		for _, x := range v {
			wipeRP(x)
		}
		clear(v)
	case rpMap:
		for _, x := range v {
			wipeRP(x)
		}
		clear(v)
	case rpFields:
		for _, x := range v {
			wipeRP(x)
		}
		clear(v)
	}
}

func (s *rpSignal) erase() {
	wipeRP(s.head)
	wipeRP(s.body)
	*s = rpSignal{}
}

func (s rpFields) fields(id int16) rpFields {
	v, _ := s[id].(rpFields)
	return v
}
func (s rpFields) binary(id int16) []byte {
	v, _ := s[id].([]byte)
	return v
}
func (s rpFields) text(id int16) string { return string(s.binary(id)) }

func (s rpFields) number(id int16) int64 {
	v, ok := s[id].(int64)
	if !ok {
		return -1
	}
	return v
}

type rpReader struct {
	*thrift.TCompactProtocol
	budget int
	ctx    context.Context
}

func (r *rpReader) value(kind thrift.TType, depth int) (any, error) {
	if depth > 16 || r.budget <= 0 {
		return nil, errRPFrame
	}
	r.budget--
	ctx := r.ctx
	switch kind {
	case thrift.STRING:
		return r.ReadBinary(ctx)
	case thrift.BOOL:
		return r.ReadBool(ctx)
	case thrift.I16:
		v, e := r.ReadI16(ctx)
		return int64(v), e
	case thrift.I32:
		v, e := r.ReadI32(ctx)
		return int64(v), e
	case thrift.I64:
		return r.ReadI64(ctx)
	case thrift.BYTE:
		return r.ReadByte(ctx)
	case thrift.DOUBLE:
		return r.ReadDouble(ctx)
	case thrift.STRUCT:
		if _, err := r.ReadStructBegin(ctx); err != nil {
			return nil, errRPFrame
		}
		out := rpFields{}
		for {
			_, typ, id, err := r.ReadFieldBegin(ctx)
			if err != nil {
				return nil, errRPFrame
			}
			if typ == thrift.STOP {
				return out, r.ReadStructEnd(ctx)
			}
			if _, dup := out[id]; dup || id <= 0 {
				return nil, errRPFrame
			}
			v, err := r.value(typ, depth+1)
			if err != nil || r.ReadFieldEnd(ctx) != nil {
				return nil, errRPFrame
			}
			out[id] = v
		}
	case thrift.MAP:
		k, v, n, err := r.ReadMapBegin(ctx)
		if err != nil || n < 0 || n > 256 {
			return nil, errRPFrame
		}
		out := rpMap{}
		for range n {
			key, err := r.value(k, depth+1)
			if err != nil {
				return nil, errRPFrame
			}
			var name string
			switch x := key.(type) {
			case []byte:
				if len(x) > 512 {
					return nil, errRPFrame
				}
				name = string(x)
			case int64:
				name = strconv.FormatInt(x, 10)
			default:
				return nil, errRPFrame
			}
			if _, dup := out[name]; dup {
				return nil, errRPFrame
			}
			out[name], err = r.value(v, depth+1)
			if err != nil {
				return nil, errRPFrame
			}
		}
		return out, r.ReadMapEnd(ctx)
	case thrift.LIST, thrift.SET:
		start, end := r.ReadListBegin, r.ReadListEnd
		if kind == thrift.SET {
			start, end = r.ReadSetBegin, r.ReadSetEnd
		}
		typ, n, err := start(ctx)
		if err != nil || n < 0 || n > 256 {
			return nil, errRPFrame
		}
		out := make([]any, n)
		for i := range out {
			out[i], err = r.value(typ, depth+1)
			if err != nil {
				return nil, errRPFrame
			}
		}
		return out, end(ctx)
	default:
		return nil, errRPFrame
	}
}

func readRP(data []byte, targets ...*rpFields) error {
	if len(data) == 0 || len(data) > maxRPFrame {
		return errRPFrame
	}
	buf := &thrift.TMemoryBuffer{Buffer: bytes.NewBuffer(data)}
	r := rpReader{thrift.NewTCompactProtocolConf(buf, &thrift.TConfiguration{MaxMessageSize: int32(len(data))}), 2048, context.Background()}
	for _, target := range targets {
		v, err := r.value(thrift.STRUCT, 0)
		if err != nil {
			return errRPFrame
		}
		*target = v.(rpFields)
	}
	if buf.Len() != 0 {
		return errRPFrame
	}
	return nil
}

// The outgoing schema only needs sets of ids, lists of structs and maps
// indexed by track or sync-state name. Never re-encode a peer-supplied tree.
func rpType(v any) thrift.TType {
	switch v.(type) {
	case int16:
		return thrift.I16
	case int32:
		return thrift.I32
	case int64:
		return thrift.I64
	case bool:
		return thrift.BOOL
	case []byte, string:
		return thrift.STRING
	case rpFields:
		return thrift.STRUCT
	case []int32, []string:
		return thrift.SET
	case []rpFields, rpModes, rpFeatures:
		return thrift.LIST
	case rpMap:
		return thrift.MAP
	}
	return thrift.STOP
}

func putRP(ctx context.Context, w *thrift.TCompactProtocol, value any) error {
	switch v := value.(type) {
	case string:
		return w.WriteString(ctx, v)
	case []byte:
		return w.WriteBinary(ctx, v)
	case int16:
		return w.WriteI16(ctx, v)
	case int32:
		return w.WriteI32(ctx, v)
	case int64:
		return w.WriteI64(ctx, v)
	case bool:
		return w.WriteBool(ctx, v)
	case rpFields:
		if w.WriteStructBegin(ctx, "") != nil {
			return errRPFrame
		}
		for _, id := range slices.Sorted(maps.Keys(v)) {
			t := rpType(v[id])
			if id <= 0 || t == thrift.STOP || w.WriteFieldBegin(ctx, "", t, id) != nil || putRP(ctx, w, v[id]) != nil || w.WriteFieldEnd(ctx) != nil {
				return errRPFrame
			}
		}
		if w.WriteFieldStop(ctx) != nil {
			return errRPFrame
		}
		return w.WriteStructEnd(ctx)
	case rpModes:
		if w.WriteListBegin(ctx, thrift.I16, len(v)) != nil {
			return errRPFrame
		}
		for _, x := range v {
			if w.WriteI16(ctx, x) != nil {
				return errRPFrame
			}
		}
		return w.WriteListEnd(ctx)
	case rpFeatures:
		if w.WriteListBegin(ctx, thrift.I32, len(v)) != nil {
			return errRPFrame
		}
		for _, x := range v {
			if w.WriteI32(ctx, x) != nil {
				return errRPFrame
			}
		}
		return w.WriteListEnd(ctx)
	case []rpFields:
		if w.WriteListBegin(ctx, thrift.STRUCT, len(v)) != nil {
			return errRPFrame
		}
		for _, entry := range v {
			if putRP(ctx, w, entry) != nil {
				return errRPFrame
			}
		}
		return w.WriteListEnd(ctx)
	case []int32:
		if w.WriteSetBegin(ctx, thrift.I32, len(v)) != nil {
			return errRPFrame
		}
		for _, n := range v {
			if w.WriteI32(ctx, n) != nil {
				return errRPFrame
			}
		}
		return w.WriteSetEnd(ctx)
	case []string:
		if w.WriteSetBegin(ctx, thrift.STRING, len(v)) != nil {
			return errRPFrame
		}
		for _, item := range v {
			if w.WriteString(ctx, item) != nil {
				return errRPFrame
			}
		}
		return w.WriteSetEnd(ctx)
	case rpMap:
		keys := slices.Sorted(maps.Keys(v))
		typ := thrift.TType(thrift.STRUCT)
		if len(keys) > 0 {
			typ = rpType(v[keys[0]])
		}
		if typ == thrift.STOP || w.WriteMapBegin(ctx, thrift.STRING, typ, len(keys)) != nil {
			return errRPFrame
		}
		for _, k := range keys {
			if rpType(v[k]) != typ || w.WriteString(ctx, k) != nil || putRP(ctx, w, v[k]) != nil {
				return errRPFrame
			}
		}
		return w.WriteMapEnd(ctx)
	}
	return errRPFrame
}

func writeRP(values ...rpFields) ([]byte, error) {
	ctx := context.Background()
	buf := thrift.NewTMemoryBuffer()
	writer := thrift.NewTCompactProtocolConf(buf, &thrift.TConfiguration{MaxMessageSize: maxRPFrame})
	for _, v := range values {
		if putRP(ctx, writer, v) != nil || buf.Len() > maxRPFrame {
			clear(buf.Bytes())
			return nil, errRPFrame
		}
	}
	return buf.Bytes(), nil
}
