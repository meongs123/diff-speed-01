;; diff-speed-01 WASM core — hand-written WAT (100% original, written in-session).
;; Pipeline: raw case JSON bytes -> JSON scan/unescape -> tokenize+intern -> unique 4-gram
;; seeds -> Fenwick chain (LEX-MIN) -> gap Myers -> diagonal profile -> banded Myers
;; (d-based band) -> patch bytes. Fallback to full Myers if the band fails.
;; Exactness net (fix round, 2026-11-27): the seed path's edit count is verified
;; against an INDEPENDENT minimal D computed by a bit-parallel LCS ($lcs_d);
;; any disagreement falls back to full Myers. Every fixed-size table has a
;; capacity + a guard: on overflow the module returns -1/-2 and solve.js
;; falls back to the exact JS floor, so no input can silently corrupt.
;; Layout budget (generator bounds: <= ~42k lines/text, <= ~5.4 MB/text,
;; D <= ~5.5k): BUFA/BUFB 6 MB each, id tables 65,536 lines, intern table
;; 98,304 distinct lines, gram/seed tables 131,072/65,536, runs 16,384.
;; No imports; memory only. Deterministic: no clock, no random, no I/O.
(module
  (memory (export "mem") 4096 8192)

  ;; ---- layout (bytes) ----
  (global $INPUT i32 (i32.const 0x000000))
  (global $BUFA i32 (i32.const 0x400000))
  (global $BUFB i32 (i32.const 0xA00000))
  (global $AID i32 (i32.const 0x1000000))
  (global $BID i32 (i32.const 0x1040000))
  (global $LTAB i32 (i32.const 0x1080000))
  (global $ITAB i32 (i32.const 0x11A0000))
  (global $GTAB i32 (i32.const 0x13A0000))
  (global $SEED i32 (i32.const 0x17A0000))
  (global $FWD i32 (i32.const 0x1820000))
  (global $BWD i32 (i32.const 0x1860000))
  (global $BITF i32 (i32.const 0x18A0000))
  (global $BITB i32 (i32.const 0x18D0000))
  (global $CHAIN i32 (i32.const 0x1900000))
  (global $SRUN i32 (i32.const 0x1980000))
  (global $GRUN i32 (i32.const 0x19A0000))
  (global $MRUN i32 (i32.const 0x19C0000))
  (global $FRUN i32 (i32.const 0x19E0000))
  (global $CHG i32 (i32.const 0x1A00000))
  (global $KD i32 (i32.const 0x1A20000))
  (global $SEG i32 (i32.const 0x1A30000))
  (global $VNODE i32 (i32.const 0x1A50000))
  (global $NODES i32 (i32.const 0x1C50000))
  (global $OUT i32 (i32.const 0xF000000))

  ;; ---- capacities (entries unless noted) ----
  (global $BUF_CAP i32 (i32.const 0x600000))
  (global $AID_CAP i32 (i32.const 65536))
  (global $LTAB_CAP i32 (i32.const 98304))
  (global $ITAB_CAP i32 (i32.const 131072))
  (global $GTAB_CAP i32 (i32.const 131072))
  (global $SEED_CAP i32 (i32.const 65536))
  (global $BIT_CAP i32 (i32.const 49152))
  (global $RUN_CAP i32 (i32.const 16384))
  (global $CHG_CAP i32 (i32.const 8192))
  (global $KD_CAP i32 (i32.const 16384))
  (global $SEG_CAP i32 (i32.const 16384))
  (global $VNODE_CAP i32 (i32.const 262144))
  (global $OUT_CAP i32 (i32.const 0x1000000))

  (global $ITAB_MASK i32 (i32.const 131071))
  (global $GTAB_MASK i32 (i32.const 131071))
  (global $SEED_K i32 (i32.const 4))
  (global $BAND_W i32 (i32.const 32))
  (global $BAND_W2 i32 (i32.const 256))
  (global $g_bandW (mut i32) (i32.const 32))
  (global $NODE_CAP i32 (i32.const 20000000))

  ;; ---- mutable state ----
  (global $g_nextId (mut i32) (i32.const 0))
  (global $g_nodeCount (mut i32) (i32.const 0))
  (global $g_aLen (mut i32) (i32.const 0))
  (global $g_bLen (mut i32) (i32.const 0))
  (global $g_n (mut i32) (i32.const 0))
  (global $g_m (mut i32) (i32.const 0))
  (global $g_outPos (mut i32) (i32.const 0))
  (global $g_outBad (mut i32) (i32.const 0))
  (global $g_runsCap (mut i32) (i32.const 16000))
  ;; debug readouts (exported via dbg): seed-path D, bit-parallel D, fallback code
  (global $g_dbgSeed (mut i32) (i32.const -1))
  (global $g_dbgLcs (mut i32) (i32.const -1))
  (global $g_dbgFb (mut i32) (i32.const -1))

  ;; ---- data: key strings for the JSON parser ----
  (data (i32.const 0x300000) "id\00input\00old\00new\00")
  ;; header literals for the patch writer
  (data (i32.const 0x300100) "makefun-diff/1 old=")
  (data (i32.const 0x300114) " new=")
  (data (i32.const 0x300119) " hunks=")
  (data (i32.const 0x300120) " deleted=")
  (data (i32.const 0x300129) " inserted=")

  ;; 64-bit FNV-1a over u64 chunks + tail, then avalanche. Deterministic.
  (func $hash64 (param $ptr i32) (param $len i32) (result i64)
    (local $h i64) (local $p i32) (local $end i32) (local $c i64)
    (local.set $h (i64.const 0xCBF29CE484222325))
    (local.set $p (local.get $ptr))
    (local.set $end (i32.add (local.get $ptr) (local.get $len)))
    (block $d8
      (loop $l8
        (br_if $d8 (i32.gt_u (i32.add (local.get $p) (i32.const 8)) (local.get $end)))
        (local.set $c (i64.load align=1 (local.get $p)))
        (local.set $h (i64.mul (i64.xor (local.get $h) (local.get $c)) (i64.const 0x100000001B3)))
        (local.set $p (i32.add (local.get $p) (i32.const 8)))
        (br $l8)))
    (block $d1
      (loop $l1
        (br_if $d1 (i32.ge_u (local.get $p) (local.get $end)))
        (local.set $h (i64.mul (i64.xor (local.get $h) (i64.extend_i32_u (i32.load8_u (local.get $p)))) (i64.const 0x100000001B3)))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (br $l1)))
    (local.set $h (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 33))))
    (local.set $h (i64.mul (local.get $h) (i64.const 0xFF51AFD7ED558CCD)))
    (local.set $h (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 33))))
    (local.get $h))

  ;; byte equality of two regions (8-byte fast path + tail). Returns 1 if equal.
  (func $bytes_eq (param $p1 i32) (param $p2 i32) (param $len i32) (result i32)
    (local $end i32) (local $a i32) (local $b i32)
    (local.set $end (i32.add (local.get $p1) (local.get $len)))
    (local.set $a (local.get $p1))
    (local.set $b (local.get $p2))
    (block $d8
      (loop $l8
        (br_if $d8 (i32.gt_u (i32.add (local.get $a) (i32.const 8)) (local.get $end)))
        (if (i64.ne (i64.load align=1 (local.get $a)) (i64.load align=1 (local.get $b))) (then (return (i32.const 0))))
        (local.set $a (i32.add (local.get $a) (i32.const 8)))
        (local.set $b (i32.add (local.get $b) (i32.const 8)))
        (br $l8)))
    (block $d1
      (loop $l1
        (br_if $d1 (i32.ge_u (local.get $a) (local.get $end)))
        (if (i32.ne (i32.load8_u (local.get $a)) (i32.load8_u (local.get $b))) (then (return (i32.const 0))))
        (local.set $a (i32.add (local.get $a) (i32.const 1)))
        (local.set $b (i32.add (local.get $b) (i32.const 1)))
        (br $l1)))
    (i32.const 1))

  ;; one hex digit value, or -1.
  (func $hexval (param $c i32) (result i32)
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 48)) (i32.le_u (local.get $c) (i32.const 57)))
      (then (return (i32.sub (local.get $c) (i32.const 48)))))
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 97)) (i32.le_u (local.get $c) (i32.const 102)))
      (then (return (i32.add (i32.sub (local.get $c) (i32.const 97)) (i32.const 10)))))
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 65)) (i32.le_u (local.get $c) (i32.const 70)))
      (then (return (i32.add (i32.sub (local.get $c) (i32.const 65)) (i32.const 10)))))
    (i32.const -1))

  ;; read 4 hex digits at $p as a code unit; -1 on invalid.
  (func $hex4 (param $p i32) (result i32)
    (local $v i32) (local $d i32) (local $i i32)
    (local.set $v (i32.const 0))
    (local.set $i (i32.const 0))
    (block $bad
      (loop $l
        (br_if $bad (i32.ge_u (local.get $i) (i32.const 4)))
        (local.set $d (call $hexval (i32.load8_u (i32.add (local.get $p) (local.get $i)))))
        (if (i32.lt_s (local.get $d) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $v (i32.or (i32.shl (local.get $v) (i32.const 4)) (local.get $d)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (local.get $v))

  ;; UTF-8 encode code point $cp at $out; returns bytes written (1..4).
  (func $utf8_encode (param $cp i32) (param $out i32) (result i32)
    (if (i32.lt_u (local.get $cp) (i32.const 0x80))
      (then (i32.store8 (local.get $out) (local.get $cp)) (return (i32.const 1))))
    (if (i32.lt_u (local.get $cp) (i32.const 0x800))
      (then
        (i32.store8 (local.get $out) (i32.or (i32.const 0xC0) (i32.shr_u (local.get $cp) (i32.const 6))))
        (i32.store8 (i32.add (local.get $out) (i32.const 1)) (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
        (return (i32.const 2))))
    (if (i32.lt_u (local.get $cp) (i32.const 0x10000))
      (then
        (i32.store8 (local.get $out) (i32.or (i32.const 0xE0) (i32.shr_u (local.get $cp) (i32.const 12))))
        (i32.store8 (i32.add (local.get $out) (i32.const 1)) (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 0x3F))))
        (i32.store8 (i32.add (local.get $out) (i32.const 2)) (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
        (return (i32.const 3))))
    (i32.store8 (local.get $out) (i32.or (i32.const 0xF0) (i32.shr_u (local.get $cp) (i32.const 18))))
    (i32.store8 (i32.add (local.get $out) (i32.const 1)) (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 12)) (i32.const 0x3F))))
    (i32.store8 (i32.add (local.get $out) (i32.const 2)) (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 0x3F))))
    (i32.store8 (i32.add (local.get $out) (i32.const 3)) (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
    (i32.const 4))

  ;; ---- output helpers (patch writer) ----
  ;; Guarded: $g_outBad is set (and the write skipped) if the patch would
  ;; pass $OUT_CAP; $emit then fails so solve.js falls back to the JS floor.
  (func $out_byte (param $b i32)
    (if (i32.ge_u (global.get $g_outPos) (global.get $OUT_CAP))
      (then (global.set $g_outBad (i32.const 1)) (return)))
    (i32.store8 (i32.add (global.get $OUT) (global.get $g_outPos)) (local.get $b))
    (global.set $g_outPos (i32.add (global.get $g_outPos) (i32.const 1))))
  (func $out_bytes (param $ptr i32) (param $len i32)
    (if (i32.gt_u (local.get $len) (i32.const 0))
      (then
        (if (i32.gt_u (i32.add (global.get $g_outPos) (local.get $len)) (global.get $OUT_CAP))
          (then (global.set $g_outBad (i32.const 1)) (return)))
        (memory.copy (i32.add (global.get $OUT) (global.get $g_outPos)) (local.get $ptr) (local.get $len))
        (global.set $g_outPos (i32.add (global.get $g_outPos) (local.get $len))))))
  ;; write a non-negative decimal integer.
  (func $out_int (param $v i32)
    (local $buf i32) (local $n i32) (local $d i32) (local $i i32)
    (local.set $buf (i32.const 0x301000))
    (local.set $n (local.get $v))
    (local.set $i (i32.const 0))
    (if (i32.eqz (local.get $n))
      (then (call $out_byte (i32.const 48)) (return)))
    (block $d
      (loop $l
        (br_if $d (i32.eqz (local.get $n)))
        (local.set $d (i32.rem_u (local.get $n) (i32.const 10)))
        (i32.store8 (i32.add (local.get $buf) (local.get $i)) (i32.add (local.get $d) (i32.const 48)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (local.set $n (i32.div_u (local.get $n) (i32.const 10)))
        (br $l)))
    (block $w
      (loop $r
        (br_if $w (i32.eqz (local.get $i)))
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (call $out_byte (i32.load8_u (i32.add (local.get $buf) (local.get $i))))
        (br $r))))

  ;; ---- JSON scanning / unescape ----
  ;; Unescape a JSON string: $p at opening quote, $end = input end, $out = dest.
  ;; Returns (newP, outLen); (0, -1) on error.
  (func $unescape (param $p i32) (param $end i32) (param $out i32) (result i32 i32)
    (local $q i32) (local $olen i32) (local $v v128) (local $mask i32) (local $bit i32)
    (local $b i32) (local $e i32) (local $cp i32) (local $cp2 i32) (local $n i32)
    (local.set $q (i32.add (local.get $p) (i32.const 1)))
    (local.set $olen (i32.const 0))
    (block $done
      (loop $main
        (if (i32.ge_u (local.get $q) (local.get $end)) (then (return (i32.const 0) (i32.const -1))))
        (if (i32.le_u (i32.add (local.get $q) (i32.const 16)) (local.get $end))
          (then
            (local.set $v (v128.load (local.get $q)))
            (local.set $mask (i32.or
              (i8x16.bitmask (i8x16.eq (local.get $v) (i8x16.splat (i32.const 92))))
              (i8x16.bitmask (i8x16.eq (local.get $v) (i8x16.splat (i32.const 34))))))
            (if (i32.eqz (local.get $mask))
              (then
                (v128.store (i32.add (local.get $out) (local.get $olen)) (local.get $v))
                (local.set $q (i32.add (local.get $q) (i32.const 16)))
                (local.set $olen (i32.add (local.get $olen) (i32.const 16)))
                (br $main))
              (else
                (local.set $bit (i32.ctz (local.get $mask)))
                (if (i32.gt_u (local.get $bit) (i32.const 0))
                  (then
                    (memory.copy (i32.add (local.get $out) (local.get $olen)) (local.get $q) (local.get $bit))
                    (local.set $q (i32.add (local.get $q) (local.get $bit)))
                    (local.set $olen (i32.add (local.get $olen) (local.get $bit)))))))))
        (local.set $b (i32.load8_u (local.get $q)))
        (if (i32.eq (local.get $b) (i32.const 34))
          (then (return (i32.add (local.get $q) (i32.const 1)) (local.get $olen))))
        (if (i32.eq (local.get $b) (i32.const 92))
          (then
            (if (i32.ge_u (i32.add (local.get $q) (i32.const 1)) (local.get $end)) (then (return (i32.const 0) (i32.const -1))))
            (local.set $e (i32.load8_u (i32.add (local.get $q) (i32.const 1))))
            (if (i32.eq (local.get $e) (i32.const 110))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 10)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 114))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 13)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 116))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 9)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 98))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 8)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 102))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 12)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 47))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 47)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 92))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 92)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 34))
              (then (i32.store8 (i32.add (local.get $out) (local.get $olen)) (i32.const 34)) (local.set $olen (i32.add (local.get $olen) (i32.const 1))) (local.set $q (i32.add (local.get $q) (i32.const 2))) (br $main)))
            (if (i32.eq (local.get $e) (i32.const 117))
              (then
                (if (i32.gt_u (i32.add (local.get $q) (i32.const 6)) (local.get $end)) (then (return (i32.const 0) (i32.const -1))))
                (local.set $cp (call $hex4 (i32.add (local.get $q) (i32.const 2))))
                (if (i32.lt_s (local.get $cp) (i32.const 0)) (then (return (i32.const 0) (i32.const -1))))
                (local.set $q (i32.add (local.get $q) (i32.const 6)))
                (if (i32.and (i32.ge_u (local.get $cp) (i32.const 0xD800)) (i32.le_u (local.get $cp) (i32.const 0xDBFF)))
                  (then
                    (if (i32.and (i32.and
                          (i32.le_u (i32.add (local.get $q) (i32.const 6)) (local.get $end))
                          (i32.eq (i32.load8_u (local.get $q)) (i32.const 92)))
                          (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 1))) (i32.const 117)))
                      (then
                        (local.set $cp2 (call $hex4 (i32.add (local.get $q) (i32.const 2))))
                        (if (i32.and (i32.ge_u (local.get $cp2) (i32.const 0xDC00)) (i32.le_u (local.get $cp2) (i32.const 0xDFFF)))
                          (then
                            (local.set $cp (i32.add (i32.const 0x10000) (i32.add (i32.shl (i32.sub (local.get $cp) (i32.const 0xD800)) (i32.const 10)) (i32.sub (local.get $cp2) (i32.const 0xDC00)))))
                            (local.set $q (i32.add (local.get $q) (i32.const 6))))
                          (else (local.set $cp (i32.const 0xFFFD)))))
                      (else (local.set $cp (i32.const 0xFFFD)))))
                  (else
                    (if (i32.and (i32.ge_u (local.get $cp) (i32.const 0xDC00)) (i32.le_u (local.get $cp) (i32.const 0xDFFF)))
                      (then (local.set $cp (i32.const 0xFFFD))))))
                (local.set $n (call $utf8_encode (local.get $cp) (i32.add (local.get $out) (local.get $olen))))
                (local.set $olen (i32.add (local.get $olen) (local.get $n)))
                (br $main)))
            (return (i32.const 0) (i32.const -1)))
          (else
            (i32.store8 (i32.add (local.get $out) (local.get $olen)) (local.get $b))
            (local.set $olen (i32.add (local.get $olen) (i32.const 1)))
            (local.set $q (i32.add (local.get $q) (i32.const 1)))
            (br $main)))))
    (unreachable))

  (func $skip_ws (param $p i32) (param $end i32) (result i32)
    (local $c i32)
    (block $d
      (loop $l
        (br_if $d (i32.ge_u (local.get $p) (local.get $end)))
        (local.set $c (i32.load8_u (local.get $p)))
        (if (i32.or (i32.or (i32.eq (local.get $c) (i32.const 32)) (i32.eq (local.get $c) (i32.const 9)))
                    (i32.or (i32.eq (local.get $c) (i32.const 10)) (i32.eq (local.get $c) (i32.const 13))))
          (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $l))
          (else (br $d)))))
    (local.get $p))

  ;; skip a JSON string (p at opening quote); returns position past closing quote, or 0.
  (func $skip_string (param $p i32) (param $end i32) (result i32)
    (local $q i32) (local $b i32)
    (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 34)))
      (then (return (i32.const 0))))
    (local.set $q (i32.add (local.get $p) (i32.const 1)))
    (block $d
      (loop $l
        (if (i32.ge_u (local.get $q) (local.get $end)) (then (return (i32.const 0))))
        (local.set $b (i32.load8_u (local.get $q)))
        (if (i32.eq (local.get $b) (i32.const 34)) (then (return (i32.add (local.get $q) (i32.const 1)))))
        (if (i32.eq (local.get $b) (i32.const 92))
          (then
            (local.set $q (i32.add (local.get $q) (i32.const 2)))
            (if (i32.eq (i32.load8_u (i32.sub (local.get $q) (i32.const 1))) (i32.const 117))
              (then (local.set $q (i32.add (local.get $q) (i32.const 4))))))
          (else (local.set $q (i32.add (local.get $q) (i32.const 1)))))
        (br $l)))
    (i32.const 0))

  ;; parse a JSON object key (p at opening quote) into KEYBUF (0x302000); returns (p', klen), or (0,-1).
  (func $parse_key (param $p i32) (param $end i32) (result i32 i32)
    (local $q i32) (local $klen i32) (local $b i32)
    (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 34)))
      (then (return (i32.const 0) (i32.const -1))))
    (local.set $q (i32.add (local.get $p) (i32.const 1)))
    (local.set $klen (i32.const 0))
    (block $d
      (loop $l
        (if (i32.ge_u (local.get $q) (local.get $end)) (then (return (i32.const 0) (i32.const -1))))
        (local.set $b (i32.load8_u (local.get $q)))
        (if (i32.eq (local.get $b) (i32.const 34))
          (then (return (i32.add (local.get $q) (i32.const 1)) (local.get $klen))))
        (if (i32.eq (local.get $b) (i32.const 92)) (then (return (i32.const 0) (i32.const -1))))
        (i32.store8 (i32.add (i32.const 0x302000) (local.get $klen)) (local.get $b))
        (local.set $klen (i32.add (local.get $klen) (i32.const 1)))
        (local.set $q (i32.add (local.get $q) (i32.const 1)))
        (br $l)))
    (i32.const 0) (i32.const -1))

  ;; key in KEYBUF (len $klen) equals the string at $str (len $slen)?
  (func $key_is (param $klen i32) (param $str i32) (param $slen i32) (result i32)
    (if (i32.ne (local.get $klen) (local.get $slen)) (then (return (i32.const 0))))
    (call $bytes_eq (i32.const 0x302000) (local.get $str) (local.get $klen)))

  ;; Parse {"id": "...", "input": {"old": "...", "new": "..."}}.
  ;; On success sets $g_aLen/$g_bLen and returns 0; else -1.
  (func $parse_json (param $ptr i32) (param $len i32) (result i32)
    (local $p i32) (local $end i32) (local $klen i32) (local $np i32)
    (local $q i32) (local $olen i32) (local $isOld i32)
    (local.set $end (i32.add (local.get $ptr) (local.get $len)))
    (local.set $p (call $skip_ws (local.get $ptr) (local.get $end)))
    (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 123)))
      (then (return (i32.const -1))))
    (local.set $p (i32.add (local.get $p) (i32.const 1)))
    (block $top_done
      (loop $top
        (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
        (if (i32.and (i32.lt_u (local.get $p) (local.get $end)) (i32.eq (i32.load8_u (local.get $p)) (i32.const 125)))
          (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $top_done)))
        (call $parse_key (local.get $p) (local.get $end))
        (local.set $klen) (local.set $np)
        (if (i32.lt_s (local.get $klen) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $p (local.get $np))
        (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
        (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 58)))
          (then (return (i32.const -1))))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
        (if (call $key_is (local.get $klen) (i32.const 0x300000) (i32.const 2))
          (then
            (local.set $p (call $skip_string (local.get $p) (local.get $end)))
            (if (i32.eqz (local.get $p)) (then (return (i32.const -1)))))
          (else
            (if (call $key_is (local.get $klen) (i32.const 0x300003) (i32.const 5))
              (then
                (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 123)))
                  (then (return (i32.const -1))))
                (local.set $p (i32.add (local.get $p) (i32.const 1)))
                (block $in_done
                  (loop $in
                    (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
                    (if (i32.and (i32.lt_u (local.get $p) (local.get $end)) (i32.eq (i32.load8_u (local.get $p)) (i32.const 125)))
                      (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $in_done)))
                    (call $parse_key (local.get $p) (local.get $end))
                    (local.set $klen) (local.set $np)
                    (if (i32.lt_s (local.get $klen) (i32.const 0)) (then (return (i32.const -1))))
                    (local.set $p (local.get $np))
                    (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
                    (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 58)))
                      (then (return (i32.const -1))))
                    (local.set $p (i32.add (local.get $p) (i32.const 1)))
                    (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
                    (local.set $isOld (call $key_is (local.get $klen) (i32.const 0x300009) (i32.const 3)))
                    (if (i32.or (local.get $isOld) (call $key_is (local.get $klen) (i32.const 0x30000D) (i32.const 3)))
                      (then
                        (if (i32.or (i32.ge_u (local.get $p) (local.get $end)) (i32.ne (i32.load8_u (local.get $p)) (i32.const 34)))
                          (then (return (i32.const -1))))
                        (if (local.get $isOld)
                          (then
                            (call $unescape (local.get $p) (local.get $end) (global.get $BUFA))
                            (local.set $olen) (local.set $q)
                            (if (i32.lt_s (local.get $olen) (i32.const 0)) (then (return (i32.const -1))))
                            (global.set $g_aLen (local.get $olen))
                            (local.set $p (local.get $q)))
                          (else
                            (call $unescape (local.get $p) (local.get $end) (global.get $BUFB))
                            (local.set $olen) (local.set $q)
                            (if (i32.lt_s (local.get $olen) (i32.const 0)) (then (return (i32.const -1))))
                            (global.set $g_bLen (local.get $olen))
                            (local.set $p (local.get $q)))))
                      (else (return (i32.const -1))))
                    (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
                    (if (i32.ge_u (local.get $p) (local.get $end)) (then (return (i32.const -1))))
                    (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 44))
                      (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $in)))
                    (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 125))
                      (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $in_done)))
                    (return (i32.const -1))))
              )(else (return (i32.const -1))))))
        (local.set $p (call $skip_ws (local.get $p) (local.get $end)))
        (if (i32.ge_u (local.get $p) (local.get $end)) (then (return (i32.const -1))))
        (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 44))
          (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $top)))
        (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 125))
          (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $top_done)))
        (return (i32.const -1))))
    (i32.const 0))

  ;; ---- tokenize + intern ----
  ;; Intern one line [$ptr, $ptr+$len) from buffer $bufBase (flag $bufFlag: 0=A, 1=B).
  ;; Writes its id at $ids[$count]; returns $count+1.
  (func $intern_line (param $ptr i32) (param $len i32) (param $bufBase i32) (param $bufFlag i32) (param $ids i32) (param $count i32) (result i32)
    (local $hash i64) (local $slot i32) (local $id i32) (local $sh i64)
    (local $sid i32) (local $sbuf i32) (local $soff i32) (local $slen i32) (local $saddr i32)
    (local $probes i32)
    (local.set $hash (call $hash64 (local.get $ptr) (local.get $len)))
    (local.set $slot (i32.and (i32.wrap_i64 (local.get $hash)) (global.get $ITAB_MASK)))
    (local.set $probes (i32.const 0))
    (block $done
      (loop $probe
        ;; Guard: a full intern table (distinct lines >= ITAB_CAP) ends the
        ;; probe instead of looping forever; caller falls back to JS floor.
        (local.set $probes (i32.add (local.get $probes) (i32.const 1)))
        (if (i32.gt_u (local.get $probes) (global.get $ITAB_CAP)) (then (return (i32.const -1))))
        (local.set $id (i32.load (i32.add (global.get $ITAB) (i32.mul (local.get $slot) (i32.const 16)))))
        (if (i32.eq (local.get $id) (i32.const -1))
          (then
            ;; new line: assign id
            (if (i32.ge_u (global.get $g_nextId) (global.get $LTAB_CAP)) (then (return (i32.const -1))))
            (local.set $sid (global.get $g_nextId))
            (global.set $g_nextId (i32.add (global.get $g_nextId) (i32.const 1)))
            (i32.store (i32.add (global.get $LTAB) (i32.mul (local.get $sid) (i32.const 12))) (local.get $bufFlag))
            (i32.store (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $sid) (i32.const 12))) (i32.const 4)) (i32.sub (local.get $ptr) (local.get $bufBase)))
            (i32.store (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $sid) (i32.const 12))) (i32.const 8)) (local.get $len))
            (i32.store (i32.add (global.get $ITAB) (i32.mul (local.get $slot) (i32.const 16))) (local.get $sid))
            (i64.store (i32.add (i32.add (global.get $ITAB) (i32.mul (local.get $slot) (i32.const 16))) (i32.const 8)) (local.get $hash))
            (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $sid))
            (return (i32.add (local.get $count) (i32.const 1)))))
        (local.set $sh (i64.load (i32.add (i32.add (global.get $ITAB) (i32.mul (local.get $slot) (i32.const 16))) (i32.const 8))))
        (if (i64.eq (local.get $sh) (local.get $hash))
          (then
            (local.set $sbuf (i32.load (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12)))))
            (local.set $soff (i32.load (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12))) (i32.const 4))))
            (local.set $slen (i32.load (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12))) (i32.const 8))))
            (if (i32.eq (local.get $slen) (local.get $len))
              (then
                (local.set $saddr (i32.add (if (result i32) (i32.eqz (local.get $sbuf)) (then (global.get $BUFA)) (else (global.get $BUFB))) (local.get $soff)))
                (if (call $bytes_eq (local.get $ptr) (local.get $saddr) (local.get $len))
                  (then
                    (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $id))
                    (return (i32.add (local.get $count) (i32.const 1)))))))))
        ;; collision / different line: next slot
        (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (global.get $ITAB_MASK)))
        (br $probe)))
    (unreachable))

  ;; Tokenize buffer [$buf, $buf+$len) into lines (each keeps its trailing \n; the
  ;; last piece is kept bare iff non-empty) and intern them; returns line count,
  ;; or -1 when the id array ($AID_CAP) or the intern table overflows.
  (func $intern (param $buf i32) (param $len i32) (param $bufFlag i32) (param $ids i32) (result i32)
    (local $p i32) (local $end i32) (local $lineStart i32) (local $count i32)
    (local $v v128) (local $mask i32) (local $bit i32) (local $b i32) (local $ll i32)
    (local.set $p (local.get $buf))
    (local.set $end (i32.add (local.get $buf) (local.get $len)))
    (local.set $lineStart (local.get $buf))
    (local.set $count (i32.const 0))
    (block $done
      (loop $main
        (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
        (if (i32.ge_u (i32.sub (local.get $end) (local.get $p)) (i32.const 16))
          (then
            (local.set $v (v128.load align=1 (local.get $p)))
            (local.set $mask (i8x16.bitmask (i8x16.eq (local.get $v) (i8x16.splat (i32.const 10)))))
            (if (i32.eqz (local.get $mask))
              (then (local.set $p (i32.add (local.get $p) (i32.const 16))) (br $main))
              (else
                (local.set $bit (i32.ctz (local.get $mask)))
                (local.set $ll (i32.sub (i32.add (i32.add (local.get $p) (local.get $bit)) (i32.const 1)) (local.get $lineStart)))
                (if (i32.ge_u (local.get $count) (global.get $AID_CAP)) (then (return (i32.const -1))))
                (local.set $count (call $intern_line (local.get $lineStart) (local.get $ll) (local.get $buf) (local.get $bufFlag) (local.get $ids) (local.get $count)))
                (if (i32.lt_s (local.get $count) (i32.const 0)) (then (return (i32.const -1))))
                (local.set $p (i32.add (i32.add (local.get $p) (local.get $bit)) (i32.const 1)))
                (local.set $lineStart (local.get $p))
                (br $main))))
          (else
            (local.set $b (i32.load8_u (local.get $p)))
            (if (i32.eq (local.get $b) (i32.const 10))
              (then
                (local.set $ll (i32.sub (i32.add (local.get $p) (i32.const 1)) (local.get $lineStart)))
                (if (i32.ge_u (local.get $count) (global.get $AID_CAP)) (then (return (i32.const -1))))
                (local.set $count (call $intern_line (local.get $lineStart) (local.get $ll) (local.get $buf) (local.get $bufFlag) (local.get $ids) (local.get $count)))
                (if (i32.lt_s (local.get $count) (i32.const 0)) (then (return (i32.const -1))))
                (local.set $p (i32.add (local.get $p) (i32.const 1)))
                (local.set $lineStart (local.get $p)))
              (else (local.set $p (i32.add (local.get $p) (i32.const 1)))))
            (br $main)))))
    (if (i32.lt_u (local.get $lineStart) (local.get $end))
      (then
        (if (i32.ge_u (local.get $count) (global.get $AID_CAP)) (then (return (i32.const -1))))
        (local.set $count (call $intern_line (local.get $lineStart) (i32.sub (local.get $end) (local.get $lineStart)) (local.get $buf) (local.get $bufFlag) (local.get $ids) (local.get $count)))
        (if (i32.lt_s (local.get $count) (i32.const 0)) (then (return (i32.const -1))))))
    (local.get $count))

  ;; ---- 4-gram seeds ----
  (func $gram_hash (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i64)
    (local $h i64)
    (local.set $h (i64.extend_i32_u (local.get $a)))
    (local.set $h (i64.xor (i64.mul (local.get $h) (i64.const 0x9E3779B97F4A7C15)) (i64.extend_i32_u (local.get $b))))
    (local.set $h (i64.xor (i64.mul (local.get $h) (i64.const 0x9E3779B97F4A7C15)) (i64.extend_i32_u (local.get $c))))
    (local.set $h (i64.xor (i64.mul (local.get $h) (i64.const 0x9E3779B97F4A7C15)) (i64.extend_i32_u (local.get $d))))
    (local.set $h (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 33))))
    (local.set $h (i64.mul (local.get $h) (i64.const 0xFF51AFD7ED558CCD)))
    (local.set $h (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 33))))
    (local.get $h))

  ;; find a gram slot; -1 if absent, -2 if the table is full (guarded probe).
  ;; Slot layout (32B): id0,id1,id2,id3,countA,countB,aPos,bPos.
  (func $gram_find (param $a i32) (param $b i32) (param $c i32) (param $d i32) (param $h i64) (result i32)
    (local $slot i32) (local $base i32) (local $id0 i32) (local $probes i32)
    (local.set $slot (i32.and (i32.wrap_i64 (local.get $h)) (global.get $GTAB_MASK)))
    (local.set $probes (i32.const 0))
    (block $done
      (loop $probe
        (local.set $probes (i32.add (local.get $probes) (i32.const 1)))
        (if (i32.gt_u (local.get $probes) (global.get $GTAB_CAP)) (then (return (i32.const -2))))
        (local.set $base (i32.add (global.get $GTAB) (i32.mul (local.get $slot) (i32.const 32))))
        (local.set $id0 (i32.load (local.get $base)))
        (if (i32.eq (local.get $id0) (i32.const -1)) (then (return (i32.const -1))))
        (if (i32.and
              (i32.eq (local.get $id0) (local.get $a))
              (i32.and
                (i32.eq (i32.load (i32.add (local.get $base) (i32.const 4))) (local.get $b))
                (i32.and
                  (i32.eq (i32.load (i32.add (local.get $base) (i32.const 8))) (local.get $c))
                  (i32.eq (i32.load (i32.add (local.get $base) (i32.const 12))) (local.get $d)))))
          (then (return (local.get $slot))))
        (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (global.get $GTAB_MASK)))
        (br $probe)))
    (i32.const -1))

  ;; find or create a gram slot (initialises counts to 0, aPos/bPos to -1).
  ;; Returns -1 when the table is full (guarded probe).
  (func $gram_insert (param $a i32) (param $b i32) (param $c i32) (param $d i32) (param $h i64) (result i32)
    (local $slot i32) (local $base i32) (local $id0 i32) (local $probes i32)
    (local.set $slot (i32.and (i32.wrap_i64 (local.get $h)) (global.get $GTAB_MASK)))
    (local.set $probes (i32.const 0))
    (block $done
      (loop $probe
        (local.set $probes (i32.add (local.get $probes) (i32.const 1)))
        (if (i32.gt_u (local.get $probes) (global.get $GTAB_CAP)) (then (return (i32.const -1))))
        (local.set $base (i32.add (global.get $GTAB) (i32.mul (local.get $slot) (i32.const 32))))
        (local.set $id0 (i32.load (local.get $base)))
        (if (i32.eq (local.get $id0) (i32.const -1))
          (then
            (i32.store (local.get $base) (local.get $a))
            (i32.store (i32.add (local.get $base) (i32.const 4)) (local.get $b))
            (i32.store (i32.add (local.get $base) (i32.const 8)) (local.get $c))
            (i32.store (i32.add (local.get $base) (i32.const 12)) (local.get $d))
            (i32.store (i32.add (local.get $base) (i32.const 16)) (i32.const 0))
            (i32.store (i32.add (local.get $base) (i32.const 20)) (i32.const 0))
            (i32.store (i32.add (local.get $base) (i32.const 24)) (i32.const -1))
            (i32.store (i32.add (local.get $base) (i32.const 28)) (i32.const -1))
            (return (local.get $slot))))
        (if (i32.and
              (i32.eq (local.get $id0) (local.get $a))
              (i32.and
                (i32.eq (i32.load (i32.add (local.get $base) (i32.const 4))) (local.get $b))
                (i32.and
                  (i32.eq (i32.load (i32.add (local.get $base) (i32.const 8))) (local.get $c))
                  (i32.eq (i32.load (i32.add (local.get $base) (i32.const 12))) (local.get $d)))))
          (then (return (local.get $slot))))
        (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (global.get $GTAB_MASK)))
        (br $probe)))
    (i32.const -1))

  ;; Build unique-4-gram seeds over the middle [a0,a1) x [b0,b1); seeds are middle coords.
  ;; Writes (i,j) pairs to SEED; returns the seed count, or -1 on overflow
  ;; (gram table full / SEED cap); the caller then falls back to full Myers.
  (func $build_seeds (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (result i32)
    (local $nn i32) (local $mm i32) (local $K i32) (local $j i32) (local $i i32)
    (local $h i64) (local $slot i32) (local $base i32) (local $cnt i32) (local $nseed i32)
    (local $ca i32) (local $cb i32) (local $bpos i32)
    (local.set $nn (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $mm (i32.sub (local.get $b1) (local.get $b0)))
    (local.set $K (global.get $SEED_K))
    (memory.fill (global.get $GTAB) (i32.const 0xFF) (i32.const 4194304))
    ;; pass 1: B grams
    (local.set $j (i32.const 0))
    (block $d1
      (loop $l1
        (br_if $d1 (i32.gt_u (i32.add (local.get $j) (local.get $K)) (local.get $mm)))
        (local.set $h (call $gram_hash
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (local.get $b0) (local.get $j)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 3)) (i32.const 4))))))
        (local.set $slot (call $gram_insert
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (local.get $b0) (local.get $j)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (i32.add (local.get $b0) (local.get $j)) (i32.const 3)) (i32.const 4))))
          (local.get $h)))
        (if (i32.lt_s (local.get $slot) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $base (i32.add (global.get $GTAB) (i32.mul (local.get $slot) (i32.const 32))))
        (local.set $cnt (i32.load (i32.add (local.get $base) (i32.const 20))))
        (if (i32.eqz (local.get $cnt)) (then (i32.store (i32.add (local.get $base) (i32.const 28)) (local.get $j))))
        (i32.store (i32.add (local.get $base) (i32.const 20)) (i32.add (local.get $cnt) (i32.const 1)))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $l1)))
    ;; pass 2: A grams, count
    (local.set $i (i32.const 0))
    (block $d2
      (loop $l2
        (br_if $d2 (i32.gt_u (i32.add (local.get $i) (local.get $K)) (local.get $nn)))
        (local.set $h (call $gram_hash
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (local.get $i)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 3)) (i32.const 4))))))
        (local.set $slot (call $gram_find
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (local.get $i)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 3)) (i32.const 4))))
          (local.get $h)))
        (if (i32.eq (local.get $slot) (i32.const -2)) (then (return (i32.const -1))))
        (if (i32.ge_s (local.get $slot) (i32.const 0))
          (then
            (local.set $base (i32.add (global.get $GTAB) (i32.mul (local.get $slot) (i32.const 32))))
            (local.set $cnt (i32.load (i32.add (local.get $base) (i32.const 16))))
            (if (i32.eqz (local.get $cnt)) (then (i32.store (i32.add (local.get $base) (i32.const 24)) (local.get $i))))
            (i32.store (i32.add (local.get $base) (i32.const 16)) (i32.add (local.get $cnt) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l2)))
    ;; pass 3: emit unique seeds
    (local.set $i (i32.const 0))
    (local.set $nseed (i32.const 0))
    (block $d3
      (loop $l3
        (br_if $d3 (i32.gt_u (i32.add (local.get $i) (local.get $K)) (local.get $nn)))
        (local.set $h (call $gram_hash
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (local.get $i)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 3)) (i32.const 4))))))
        (local.set $slot (call $gram_find
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (local.get $i)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 1)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 2)) (i32.const 4))))
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (i32.add (local.get $a0) (local.get $i)) (i32.const 3)) (i32.const 4))))
          (local.get $h)))
        (if (i32.eq (local.get $slot) (i32.const -2)) (then (return (i32.const -1))))
        (if (i32.ge_s (local.get $slot) (i32.const 0))
          (then
            (local.set $base (i32.add (global.get $GTAB) (i32.mul (local.get $slot) (i32.const 32))))
            (local.set $ca (i32.load (i32.add (local.get $base) (i32.const 16))))
            (local.set $cb (i32.load (i32.add (local.get $base) (i32.const 20))))
            (if (i32.and (i32.eq (local.get $ca) (i32.const 1)) (i32.eq (local.get $cb) (i32.const 1)))
              (then
                (local.set $bpos (i32.load (i32.add (local.get $base) (i32.const 28))))
                (if (i32.ge_u (local.get $nseed) (global.get $SEED_CAP)) (then (return (i32.const -1))))
                (i32.store (i32.add (global.get $SEED) (i32.mul (local.get $nseed) (i32.const 8))) (local.get $i))
                (i32.store (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $nseed) (i32.const 8))) (i32.const 4)) (local.get $bpos))
                (local.set $nseed (i32.add (local.get $nseed) (i32.const 1)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l3)))
    (local.get $nseed))

  ;; ---- Fenwick trees (prefix max / suffix max) ----
  (func $bit_upd (param $bit i32) (param $n i32) (param $key i32) (param $v i32)
    (local $x i32) (local $t i32)
    (local.set $x (i32.add (local.get $key) (i32.const 1)))
    (block $d
      (loop $l
        (br_if $d (i32.gt_u (local.get $x) (local.get $n)))
        (local.set $t (i32.load (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4)))))
        (if (i32.gt_s (local.get $v) (local.get $t))
          (then (i32.store (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4))) (local.get $v)))
          (else (br $d)))
        (local.set $x (i32.add (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $l))))
  (func $bit_qry (param $bit i32) (param $key i32) (result i32)
    (local $x i32) (local $r i32) (local $t i32)
    (if (i32.lt_s (local.get $key) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $x (i32.add (local.get $key) (i32.const 1)))
    (local.set $r (i32.const 0))
    (block $d
      (loop $l
        (br_if $d (i32.eqz (local.get $x)))
        (local.set $t (i32.load (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4)))))
        (if (i32.gt_s (local.get $t) (local.get $r)) (then (local.set $r (local.get $t))))
        (local.set $x (i32.sub (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $l)))
    (local.get $r))
  (func $bitsuf_upd (param $bit i32) (param $maxJ i32) (param $key i32) (param $v i32)
    (local $x i32) (local $t i32) (local $r i32)
    (local.set $r (i32.sub (local.get $maxJ) (local.get $key)))
    (local.set $x (i32.add (local.get $r) (i32.const 1)))
    (block $d
      (loop $l
        (br_if $d (i32.gt_u (local.get $x) (i32.add (local.get $maxJ) (i32.const 1))))
        (local.set $t (i32.load (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4)))))
        (if (i32.gt_s (local.get $v) (local.get $t))
          (then (i32.store (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4))) (local.get $v)))
          (else (br $d)))
        (local.set $x (i32.add (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $l))))
  (func $bitsuf_qry (param $bit i32) (param $maxJ i32) (param $key i32) (result i32)
    (local $x i32) (local $r i32) (local $t i32) (local $rv i32)
    (local.set $rv (i32.sub (local.get $maxJ) (local.get $key)))
    (if (i32.lt_s (local.get $rv) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $x (i32.add (local.get $rv) (i32.const 1)))
    (local.set $r (i32.const 0))
    (block $d
      (loop $l
        (br_if $d (i32.eqz (local.get $x)))
        (local.set $t (i32.load (i32.add (local.get $bit) (i32.mul (local.get $x) (i32.const 4)))))
        (if (i32.gt_s (local.get $t) (local.get $r)) (then (local.set $r (local.get $t))))
        (local.set $x (i32.sub (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $l)))
    (local.get $r))

  ;; Chain seeds (SEED, $ns pairs) into CHAIN via Fenwick DP + LEX-MIN greedy.
  ;; $strict=1: the reconstruction requires the seed's forward rank to equal
  ;; the target rank exactly (v1 behaviour). $strict=0 (retry): it only needs
  ;; to reach at least the target rank -- see the note at the pick loop.
  ;; Returns chain length, or -1 on failure (BIT overflow / no pick found).
  (func $chain (param $ns i32) (param $mm i32) (param $strict i32) (result i32)
    (local $K i32) (local $idx i32) (local $ap i32) (local $curI i32) (local $j2 i32) (local $t i32)
    (local $si i32) (local $sj i32) (local $fv i32) (local $bv i32) (local $Lmax i32)
    (local $r i32) (local $target i32) (local $scan i32) (local $lastI i32) (local $lastJ i32)
    (local $clen i32) (local $g i32) (local $g0 i32) (local $maxJ i32)
    (local.set $K (global.get $SEED_K))
    (local.set $maxJ (i32.add (local.get $mm) (i32.const 2)))
    ;; Guard: the Fenwick arrays hold mm+6 entries; past $BIT_CAP the fills
    ;; would spill into the next region. Caller falls back to full Myers.
    (if (i32.gt_u (local.get $mm) (i32.sub (global.get $BIT_CAP) (i32.const 6))) (then (return (i32.const -1))))
    ;; fwd
    (memory.fill (global.get $BITF) (i32.const 0) (i32.mul (i32.add (local.get $mm) (i32.const 6)) (i32.const 4)))
    (local.set $idx (i32.const 0))
    (local.set $ap (i32.const 0))
    (block $fd
      (loop $fl
        (br_if $fd (i32.ge_u (local.get $idx) (local.get $ns)))
        (local.set $curI (i32.load (i32.add (global.get $SEED) (i32.mul (local.get $idx) (i32.const 8)))))
        (block $ad
          (loop $al
            (br_if $ad (i32.ge_u (local.get $ap) (local.get $ns)))
            (br_if $ad (i32.gt_u (i32.add (i32.load (i32.add (global.get $SEED) (i32.mul (local.get $ap) (i32.const 8)))) (local.get $K)) (local.get $curI)))
            (local.set $sj (i32.load (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $ap) (i32.const 8))) (i32.const 4))))
            (call $bit_upd (global.get $BITF) (i32.add (local.get $mm) (i32.const 2)) (i32.add (local.get $sj) (local.get $K)) (i32.load (i32.add (global.get $FWD) (i32.mul (local.get $ap) (i32.const 4)))))
            (local.set $ap (i32.add (local.get $ap) (i32.const 1)))
            (br $al)))
        (local.set $j2 (local.get $idx))
        (block $gd
          (loop $gl
            (br_if $gd (i32.ge_u (local.get $j2) (local.get $ns)))
            (br_if $gd (i32.ne (i32.load (i32.add (global.get $SEED) (i32.mul (local.get $j2) (i32.const 8)))) (local.get $curI)))
            (local.set $j2 (i32.add (local.get $j2) (i32.const 1)))
            (br $gl)))
        (local.set $t (local.get $idx))
        (block $pd
          (loop $pl
            (br_if $pd (i32.ge_u (local.get $t) (local.get $j2)))
            (local.set $sj (i32.load (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $t) (i32.const 8))) (i32.const 4))))
            (i32.store (i32.add (global.get $FWD) (i32.mul (local.get $t) (i32.const 4)))
              (i32.add (i32.const 1) (call $bit_qry (global.get $BITF) (local.get $sj))))
            (local.set $t (i32.add (local.get $t) (i32.const 1)))
            (br $pl)))
        (local.set $idx (local.get $j2))
        (br $fl)))
    ;; bwd
    (memory.fill (global.get $BITB) (i32.const 0) (i32.mul (i32.add (local.get $mm) (i32.const 6)) (i32.const 4)))
    (local.set $g (local.get $ns))
    (local.set $ap (local.get $ns))
    (block $bd
      (loop $bl
        (br_if $bd (i32.eqz (local.get $g)))
        (local.set $curI (i32.load (i32.add (global.get $SEED) (i32.mul (i32.sub (local.get $g) (i32.const 1)) (i32.const 8)))))
        (block $ad2
          (loop $al2
            (br_if $ad2 (i32.eqz (local.get $ap)))
            (br_if $ad2 (i32.lt_u (i32.load (i32.add (global.get $SEED) (i32.mul (i32.sub (local.get $ap) (i32.const 1)) (i32.const 8)))) (i32.add (local.get $curI) (local.get $K))))
            (local.set $ap (i32.sub (local.get $ap) (i32.const 1)))
            (local.set $sj (i32.load (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $ap) (i32.const 8))) (i32.const 4))))
            (call $bitsuf_upd (global.get $BITB) (local.get $maxJ) (local.get $sj) (i32.load (i32.add (global.get $BWD) (i32.mul (local.get $ap) (i32.const 4)))))
            (br $al2)))
        (local.set $g0 (local.get $g))
        (block $gd2
          (loop $gl2
            (br_if $gd2 (i32.eqz (local.get $g0)))
            (br_if $gd2 (i32.ne (i32.load (i32.add (global.get $SEED) (i32.mul (i32.sub (local.get $g0) (i32.const 1)) (i32.const 8)))) (local.get $curI)))
            (local.set $g0 (i32.sub (local.get $g0) (i32.const 1)))
            (br $gl2)))
        (local.set $t (local.get $g0))
        (block $pd2
          (loop $pl2
            (br_if $pd2 (i32.ge_u (local.get $t) (local.get $g)))
            (local.set $sj (i32.load (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $t) (i32.const 8))) (i32.const 4))))
            (i32.store (i32.add (global.get $BWD) (i32.mul (local.get $t) (i32.const 4)))
              (i32.add (i32.const 1) (call $bitsuf_qry (global.get $BITB) (local.get $maxJ) (i32.add (local.get $sj) (local.get $K)))))
            (local.set $t (i32.add (local.get $t) (i32.const 1)))
            (br $pl2)))
        (local.set $g (local.get $g0))
        (br $bl)))
    (local.set $Lmax (i32.const 0))
    (local.set $t (i32.const 0))
    (block $md
      (loop $ml
        (br_if $md (i32.ge_u (local.get $t) (local.get $ns)))
        (local.set $fv (i32.load (i32.add (global.get $FWD) (i32.mul (local.get $t) (i32.const 4)))))
        (if (i32.gt_s (local.get $fv) (local.get $Lmax)) (then (local.set $Lmax (local.get $fv))))
        (local.set $t (i32.add (local.get $t) (i32.const 1)))
        (br $ml)))
    ;; LEX-MIN reconstruction (pointer scan)
    (local.set $lastI (i32.const -1000000000))
    (local.set $lastJ (i32.const -1000000000))
    (local.set $scan (i32.const 0))
    (local.set $clen (i32.const 0))
    (local.set $r (local.get $Lmax))
    (block $rd
      (loop $rl
        (br_if $rd (i32.eqz (local.get $r)))
        (local.set $target (i32.add (i32.sub (local.get $Lmax) (local.get $r)) (i32.const 1)))
        (block $pd3
          (loop $pl3
            (if (i32.ge_u (local.get $scan) (local.get $ns)) (then (return (i32.const -1))))
            (local.set $si (i32.load (i32.add (global.get $SEED) (i32.mul (local.get $scan) (i32.const 8)))))
            (local.set $sj (i32.load (i32.add (i32.add (global.get $SEED) (i32.mul (local.get $scan) (i32.const 8))) (i32.const 4))))
            (local.set $fv (i32.load (i32.add (global.get $FWD) (i32.mul (local.get $scan) (i32.const 4)))))
            (local.set $bv (i32.load (i32.add (global.get $BWD) (i32.mul (local.get $scan) (i32.const 4)))))
            ;; Strict: fv must equal the target rank. Relaxed: fv only needs
            ;; to reach it -- a longest-chain successor can have a LARGER
            ;; forward rank (a longer chain ends there via another route),
            ;; and the strict equality is what made this scan run off the
            ;; end (chain-fail) on ~15% of cases. Compatibility with the
            ;; picked prefix plus bv == r already certifies the seed extends
            ;; the prefix to a longest chain, so the relaxed scan always
            ;; finds a pick and yields the true LEX-MIN longest chain.
            (if (if (result i32) (local.get $strict)
                  (then (i32.ne (local.get $fv) (local.get $target)))
                  (else (i32.lt_s (local.get $fv) (local.get $target))))
              (then (local.set $scan (i32.add (local.get $scan) (i32.const 1))) (br $pl3)))
            (if (i32.or
                  (i32.or (i32.lt_s (local.get $si) (local.get $lastI)) (i32.lt_s (local.get $sj) (local.get $lastJ)))
                  (i32.ne (local.get $bv) (local.get $r)))
              (then (local.set $scan (i32.add (local.get $scan) (i32.const 1))) (br $pl3)))
            ;; pick
            (i32.store (i32.add (global.get $CHAIN) (i32.mul (local.get $clen) (i32.const 8))) (local.get $si))
            (i32.store (i32.add (i32.add (global.get $CHAIN) (i32.mul (local.get $clen) (i32.const 8))) (i32.const 4)) (local.get $sj))
            (local.set $clen (i32.add (local.get $clen) (i32.const 1)))
            (local.set $lastI (i32.add (local.get $si) (local.get $K)))
            (local.set $lastJ (i32.add (local.get $sj) (local.get $K)))
            (local.set $scan (i32.add (local.get $scan) (i32.const 1)))
            (br $pd3)))
        (local.set $r (i32.sub (local.get $r) (i32.const 1)))
        (br $rl)))
    (local.get $clen))

  ;; ---- Myers (exact greedy, deletion-wins, no edge pruning) ----
  ;; Vnode: i64 per diagonal, (d<<32)|(nodeId+1); generation-checked (stale-safe).
  ;; Node: 8B at NODES+i*8: prevPacked (prev+1 in low 30 bits, kind in bits 30..31), X.

  (func $vnode_get (param $idx i32) (param $gen i32) (result i32)
    (local $v i64) (local $lo i32)
    (local.set $v (i64.load (i32.add (global.get $VNODE) (i32.mul (local.get $idx) (i32.const 8)))))
    (if (i32.ne (i32.wrap_i64 (i64.shr_u (local.get $v) (i64.const 32))) (local.get $gen)) (then (return (i32.const -1))))
    (local.set $lo (i32.wrap_i64 (local.get $v)))
    (if (i32.eqz (local.get $lo)) (then (return (i32.const -1))))
    (i32.sub (local.get $lo) (i32.const 1)))
  (func $vnode_set (param $idx i32) (param $d i32) (param $nodeId i32)
    (i64.store (i32.add (global.get $VNODE) (i32.mul (local.get $idx) (i32.const 8)))
      (i64.or (i64.shl (i64.extend_i32_u (local.get $d)) (i64.const 32)) (i64.extend_i32_u (i32.add (local.get $nodeId) (i32.const 1))))))
  (func $node_x (param $id i32) (result i32)
    (i32.load (i32.add (i32.add (global.get $NODES) (i32.mul (local.get $id) (i32.const 8))) (i32.const 4))))
  (func $node_new (param $prev i32) (param $kind i32) (param $x i32) (result i32)
    (local $id i32) (local $packed i32)
    (local.set $id (global.get $g_nodeCount))
    (global.set $g_nodeCount (i32.add (global.get $g_nodeCount) (i32.const 1)))
    (local.set $packed (i32.or (i32.and (i32.add (local.get $prev) (i32.const 1)) (i32.const 0x3FFFFFFF)) (i32.shl (local.get $kind) (i32.const 30))))
    (i32.store (i32.add (global.get $NODES) (i32.mul (local.get $id) (i32.const 8))) (local.get $packed))
    (i32.store (i32.add (i32.add (global.get $NODES) (i32.mul (local.get $id) (i32.const 8))) (i32.const 4)) (local.get $x))
    (local.get $id))

  ;; Reconstruct runs from node $finalId into $runsOut; returns run count, or -1.
  (func $reconstruct (param $finalId i32) (param $runsOut i32) (result i32)
    (local $cur i32) (local $nseg i32) (local $packed i32) (local $x i32) (local $kind i32)
    (local $prev i32) (local $px i32) (local $inc i32) (local $snake i32)
    (local $i i32) (local $j i32) (local $nruns i32) (local $sk i32) (local $sc i32) (local $lk i32)
    (local.set $cur (local.get $finalId))
    (local.set $nseg (i32.const 0))
    (block $wd
      (loop $wl
        (br_if $wd (i32.lt_s (local.get $cur) (i32.const 0)))
        (local.set $packed (i32.load (i32.add (global.get $NODES) (i32.mul (local.get $cur) (i32.const 8)))))
        (local.set $x (i32.load (i32.add (i32.add (global.get $NODES) (i32.mul (local.get $cur) (i32.const 8))) (i32.const 4))))
        (local.set $kind (i32.shr_u (local.get $packed) (i32.const 30)))
        (local.set $prev (i32.sub (i32.and (local.get $packed) (i32.const 0x3FFFFFFF)) (i32.const 1)))
        (local.set $px (if (result i32) (i32.lt_s (local.get $prev) (i32.const 0)) (then (i32.const -1)) (else (call $node_x (local.get $prev)))))
        (local.set $inc (if (result i32) (i32.eq (local.get $kind) (i32.const 1)) (then (i32.const 1)) (else (i32.const 0))))
        (local.set $snake (i32.sub (local.get $x) (i32.add (local.get $px) (local.get $inc))))
        (if (i32.gt_s (local.get $snake) (i32.const 0))
          (then
            (if (i32.ge_u (local.get $nseg) (global.get $SEG_CAP)) (then (return (i32.const -1))))
            (i32.store (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 0))
            (i32.store (i32.add (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 4)) (local.get $snake))
            (local.set $nseg (i32.add (local.get $nseg) (i32.const 1)))))
        (if (i32.eq (local.get $kind) (i32.const 1))
          (then
            (if (i32.ge_u (local.get $nseg) (global.get $SEG_CAP)) (then (return (i32.const -1))))
            (i32.store (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 1))
            (i32.store (i32.add (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 4)) (i32.const 1))
            (local.set $nseg (i32.add (local.get $nseg) (i32.const 1)))))
        (if (i32.eq (local.get $kind) (i32.const 2))
          (then
            (if (i32.ge_u (local.get $nseg) (global.get $SEG_CAP)) (then (return (i32.const -1))))
            (i32.store (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 2))
            (i32.store (i32.add (i32.add (global.get $SEG) (i32.mul (local.get $nseg) (i32.const 8))) (i32.const 4)) (i32.const 1))
            (local.set $nseg (i32.add (local.get $nseg) (i32.const 1)))))
        (local.set $cur (local.get $prev))
        (br $wl)))
    ;; reverse segments into runs, merging adjacent same-kind
    (local.set $nruns (i32.const 0))
    (local.set $i (i32.sub (local.get $nseg) (i32.const 1)))
    (block $rd
      (loop $rl
        (br_if $rd (i32.lt_s (local.get $i) (i32.const 0)))
        (local.set $sk (i32.load (i32.add (global.get $SEG) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $sc (i32.load (i32.add (i32.add (global.get $SEG) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4))))
        (if (i32.gt_u (local.get $nruns) (i32.const 0))
          (then
            (local.set $lk (i32.load (i32.add (local.get $runsOut) (i32.mul (i32.sub (local.get $nruns) (i32.const 1)) (i32.const 8)))))
            (if (i32.eq (local.get $lk) (local.get $sk))
              (then
                (i32.store (i32.add (i32.add (local.get $runsOut) (i32.mul (i32.sub (local.get $nruns) (i32.const 1)) (i32.const 8))) (i32.const 4))
                  (i32.add (i32.load (i32.add (i32.add (local.get $runsOut) (i32.mul (i32.sub (local.get $nruns) (i32.const 1)) (i32.const 8))) (i32.const 4))) (local.get $sc)))
                (local.set $i (i32.sub (local.get $i) (i32.const 1)))
                (br $rl)))))
        (if (i32.ge_u (local.get $nruns) (global.get $g_runsCap)) (then (return (i32.const -1))))
        (i32.store (i32.add (local.get $runsOut) (i32.mul (local.get $nruns) (i32.const 8))) (local.get $sk))
        (i32.store (i32.add (i32.add (local.get $runsOut) (i32.mul (local.get $nruns) (i32.const 8))) (i32.const 4)) (local.get $sc))
        (local.set $nruns (i32.add (local.get $nruns) (i32.const 1)))
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (br $rl)))
    (local.get $nruns))

  ;; Myers core. $banded=1: d-based band around Kd (Kd length $kdLen, width $BAND_W).
  ;; $dCap: stop searching past this d. $vlo/$vhi: VNODE index range to zero first.
  ;; Writes runs to $runsOut; returns run count, or -1.
  (func $myers (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32)
               (param $kdPtr i32) (param $kdLen i32) (param $banded i32) (param $dCap i32)
               (param $vlo i32) (param $vhi i32) (param $runsOut i32) (result i32)
    (local $n i32) (local $m i32) (local $maxEdit i32) (local $off i32)
    (local $x i32) (local $y i32) (local $d i32) (local $k i32) (local $idx i32)
    (local $remNode i32) (local $addNode i32) (local $canRem i32) (local $canAdd i32)
    (local $remX i32) (local $addX i32) (local $prevNode i32) (local $kind i32) (local $nx i32)
    (local $ny i32) (local $sx i32) (local $sy i32) (local $id i32)
    (local $klo i32) (local $khi i32) (local $kc i32)
    (local.set $n (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $m (i32.sub (local.get $b1) (local.get $b0)))
    (if (i32.and (i32.eqz (local.get $n)) (i32.eqz (local.get $m))) (then (return (i32.const 0))))
    (if (i32.eqz (local.get $n))
      (then
        (i32.store (local.get $runsOut) (i32.const 2))
        (i32.store (i32.add (local.get $runsOut) (i32.const 4)) (local.get $m))
        (return (i32.const 1))))
    (if (i32.eqz (local.get $m))
      (then
        (i32.store (local.get $runsOut) (i32.const 1))
        (i32.store (i32.add (local.get $runsOut) (i32.const 4)) (local.get $n))
        (return (i32.const 1))))
    (local.set $maxEdit (i32.add (local.get $n) (local.get $m)))
    (local.set $off (i32.add (local.get $maxEdit) (i32.const 1)))
    ;; Guard: the VNODE window [vlo, vhi] must lie inside the VNODE region;
    ;; outside it the fill / diagonal accesses would spill into NODES.
    ;; The caller then falls back (full Myers path: -1; solve.js: JS floor).
    (if (i32.or (i32.lt_s (local.get $vlo) (i32.const 0)) (i32.ge_u (local.get $vhi) (global.get $VNODE_CAP)))
      (then (return (i32.const -1))))
    (global.set $g_nodeCount (i32.const 0))
    (memory.fill (i32.add (global.get $VNODE) (i32.mul (local.get $vlo) (i32.const 8))) (i32.const 0)
      (i32.mul (i32.add (i32.sub (local.get $vhi) (local.get $vlo)) (i32.const 1)) (i32.const 8)))
    ;; d = 0 snake
    (local.set $x (i32.const -1))
    (local.set $y (i32.const -1))
    (block $sd
      (loop $sl
        (br_if $sd (i32.or (i32.ge_u (i32.add (local.get $x) (i32.const 1)) (local.get $n)) (i32.ge_u (i32.add (local.get $y) (i32.const 1)) (local.get $m))))
        (br_if $sd (i32.ne
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (i32.add (local.get $x) (i32.const 1))) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (local.get $b0) (i32.add (local.get $y) (i32.const 1))) (i32.const 4))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (local.set $y (i32.add (local.get $y) (i32.const 1)))
        (br $sl)))
    (local.set $id (call $node_new (i32.const -1) (i32.const 0) (local.get $x)))
    (if (i32.and (i32.ge_u (i32.add (local.get $x) (i32.const 1)) (local.get $n)) (i32.ge_u (i32.add (local.get $y) (i32.const 1)) (local.get $m)))
      (then (return (call $reconstruct (local.get $id) (local.get $runsOut)))))
    (call $vnode_set (local.get $off) (i32.const 0) (local.get $id))
    (local.set $d (i32.const 1))
    (block $dd
      (loop $dl
        (br_if $dd (i32.gt_u (local.get $d) (local.get $dCap)))
        (br_if $dd (i32.gt_u (local.get $d) (local.get $maxEdit)))
        ;; k range
        (if (local.get $banded)
          (then
            (local.set $kc (if (result i32) (i32.lt_u (local.get $d) (local.get $kdLen))
              (then (i32.load (i32.add (local.get $kdPtr) (i32.mul (local.get $d) (i32.const 4)))))
              (else (i32.load (i32.add (local.get $kdPtr) (i32.mul (i32.sub (local.get $kdLen) (i32.const 1)) (i32.const 4)))))))
            (local.set $klo (i32.sub (local.get $kc) (global.get $g_bandW)))
            (local.set $khi (i32.add (local.get $kc) (global.get $g_bandW)))
            (if (i32.lt_s (local.get $klo) (i32.sub (i32.const 0) (local.get $d))) (then (local.set $klo (i32.sub (i32.const 0) (local.get $d)))))
            (if (i32.gt_s (local.get $khi) (local.get $d)) (then (local.set $khi (local.get $d))))
            (local.set $klo (i32.add (local.get $klo) (i32.and (i32.sub (local.get $klo) (local.get $d)) (i32.const 1))))
            (local.set $khi (i32.sub (local.get $khi) (i32.and (i32.sub (local.get $khi) (local.get $d)) (i32.const 1)))))
          (else
            (local.set $klo (i32.sub (i32.const 0) (local.get $d)))
            (local.set $khi (local.get $d))))
        (local.set $k (local.get $klo))
        (block $kd
          (loop $kl
            (br_if $kd (i32.gt_s (local.get $k) (local.get $khi)))
            (local.set $idx (i32.add (local.get $off) (local.get $k)))
            (local.set $remNode (call $vnode_get (i32.sub (local.get $idx) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
            (local.set $addNode (call $vnode_get (i32.add (local.get $idx) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
            (i64.store (i32.add (global.get $VNODE) (i32.mul (i32.sub (local.get $idx) (i32.const 1)) (i32.const 8))) (i64.const 0))
            (local.set $canRem (i32.const 0))
            (local.set $canAdd (i32.const 0))
            (local.set $remX (i32.const -2))
            (local.set $addX (i32.const -2))
            (if (i32.ge_s (local.get $remNode) (i32.const 0))
              (then
                (if (i32.lt_u (i32.add (call $node_x (local.get $remNode)) (i32.const 1)) (local.get $n))
                  (then (local.set $canRem (i32.const 1)) (local.set $remX (i32.add (call $node_x (local.get $remNode)) (i32.const 1)))))))
            (if (i32.ge_s (local.get $addNode) (i32.const 0))
              (then
                (if (i32.lt_u (i32.sub (call $node_x (local.get $addNode)) (local.get $k)) (local.get $m))
                  (then (local.set $canAdd (i32.const 1)) (local.set $addX (call $node_x (local.get $addNode)))))))
            (if (i32.and (i32.eqz (local.get $canRem)) (i32.eqz (local.get $canAdd)))
              (then
                (i64.store (i32.add (global.get $VNODE) (i32.mul (local.get $idx) (i32.const 8))) (i64.const 0))
                (local.set $k (i32.add (local.get $k) (i32.const 2)))
                (br $kl)))
            (if (i32.and (local.get $canRem) (i32.or (i32.eqz (local.get $canAdd)) (i32.ge_s (local.get $remX) (local.get $addX))))
              (then (local.set $prevNode (local.get $remNode)) (local.set $kind (i32.const 1)) (local.set $nx (local.get $remX)))
              (else (local.set $prevNode (local.get $addNode)) (local.set $kind (i32.const 2)) (local.set $nx (local.get $addX))))
            (local.set $ny (i32.sub (local.get $nx) (local.get $k)))
            (local.set $sx (local.get $nx))
            (local.set $sy (local.get $ny))
            (block $snd
              (loop $snl
                (br_if $snd (i32.or (i32.ge_u (i32.add (local.get $sx) (i32.const 1)) (local.get $n)) (i32.ge_u (i32.add (local.get $sy) (i32.const 1)) (local.get $m))))
                (br_if $snd (i32.ne
                  (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $a0) (i32.add (local.get $sx) (i32.const 1))) (i32.const 4))))
                  (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (local.get $b0) (i32.add (local.get $sy) (i32.const 1))) (i32.const 4))))))
                (local.set $sx (i32.add (local.get $sx) (i32.const 1)))
                (local.set $sy (i32.add (local.get $sy) (i32.const 1)))
                (br $snl)))
            (if (i32.ge_u (global.get $g_nodeCount) (global.get $NODE_CAP)) (then (return (i32.const -1))))
            (local.set $id (call $node_new (local.get $prevNode) (local.get $kind) (local.get $sx)))
            (if (i32.and (i32.ge_u (i32.add (local.get $sx) (i32.const 1)) (local.get $n)) (i32.ge_u (i32.add (local.get $sy) (i32.const 1)) (local.get $m)))
              (then (return (call $reconstruct (local.get $id) (local.get $runsOut)))))
            (call $vnode_set (local.get $idx) (local.get $d) (local.get $id))
            (local.set $k (i32.add (local.get $k) (i32.const 2)))
            (br $kl)))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dl)))
    (i32.const -1))

  ;; ---- patch emit ----
  (func $line_addr (param $id i32) (result i32 i32)
    (local $buf i32) (local $off i32) (local $len i32)
    (local.set $buf (i32.load (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12)))))
    (local.set $off (i32.load (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12))) (i32.const 4))))
    (local.set $len (i32.load (i32.add (i32.add (global.get $LTAB) (i32.mul (local.get $id) (i32.const 12))) (i32.const 8))))
    (if (result i32) (i32.eqz (local.get $buf)) (then (i32.add (global.get $BUFA) (local.get $off))) (else (i32.add (global.get $BUFB) (local.get $off))))
    (local.get $len))
  (func $write_line (param $op i32) (param $id i32)
    (local $addr i32) (local $len i32)
    (call $line_addr (local.get $id))
    (local.set $len) (local.set $addr)
    (call $out_byte (local.get $op))
    (call $out_bytes (local.get $addr) (local.get $len))
    (if (i32.or (i32.eqz (local.get $len)) (i32.ne (i32.load8_u (i32.sub (i32.add (local.get $addr) (local.get $len)) (i32.const 1))) (i32.const 10)))
      (then (call $out_byte (i32.const 10)) (call $out_byte (i32.const 37)) (call $out_byte (i32.const 10)))))

  (func $emit (param $runsPtr i32) (param $runsCount i32) (param $n i32) (param $m i32) (result i32)
    (local $o i32) (local $p i32) (local $deleted i32) (local $inserted i32) (local $nc i32)
    (local $i i32) (local $kind i32) (local $cnt i32)
    (local $co i32) (local $cp i32) (local $cd i32) (local $ci i32)
    (local $hunks i32) (local $h i32) (local $last i32)
    (local $oldStart i32) (local $newStart i32) (local $after i32) (local $oldEnd i32) (local $newEnd i32)
    (local $at i32) (local $c i32) (local $t i32)
    (local.set $o (i32.const 0)) (local.set $p (i32.const 0))
    (local.set $deleted (i32.const 0)) (local.set $inserted (i32.const 0)) (local.set $nc (i32.const 0))
    (local.set $i (i32.const 0))
    (block $ad
      (loop $al
        (br_if $ad (i32.ge_u (local.get $i) (local.get $runsCount)))
        (local.set $kind (i32.load (i32.add (local.get $runsPtr) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $cnt (i32.load (i32.add (i32.add (local.get $runsPtr) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4))))
        (if (i32.eqz (local.get $kind))
          (then (local.set $o (i32.add (local.get $o) (local.get $cnt))) (local.set $p (i32.add (local.get $p) (local.get $cnt))))
          (else
            (if (i32.or (i32.eqz (local.get $nc))
                  (i32.or
                    (i32.ne (i32.add (i32.load (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16)))) (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 8)))) (local.get $o))
                    (i32.ne (i32.add (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 4))) (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 12)))) (local.get $p))))
              (then
                (if (i32.ge_u (local.get $nc) (global.get $CHG_CAP)) (then (return (i32.const -1))))
                (i32.store (i32.add (global.get $CHG) (i32.mul (local.get $nc) (i32.const 16))) (local.get $o))
                (i32.store (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $nc) (i32.const 16))) (i32.const 4)) (local.get $p))
                (i32.store (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $nc) (i32.const 16))) (i32.const 8)) (i32.const 0))
                (i32.store (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $nc) (i32.const 16))) (i32.const 12)) (i32.const 0))
                (local.set $nc (i32.add (local.get $nc) (i32.const 1)))))
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then
                (i32.store (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 8))
                  (i32.add (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 8))) (local.get $cnt)))
                (local.set $o (i32.add (local.get $o) (local.get $cnt)))
                (local.set $deleted (i32.add (local.get $deleted) (local.get $cnt))))
              (else
                (i32.store (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 12))
                  (i32.add (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $nc) (i32.const 1)) (i32.const 16))) (i32.const 12))) (local.get $cnt)))
                (local.set $p (i32.add (local.get $p) (local.get $cnt)))
                (local.set $inserted (i32.add (local.get $inserted) (local.get $cnt)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $al)))
    (local.set $hunks (i32.const 0))
    (local.set $i (i32.const 0))
    (block $bd
      (loop $bl
        (br_if $bd (i32.ge_u (local.get $i) (local.get $nc)))
        (if (i32.eqz (local.get $i))
          (then (local.set $hunks (i32.const 1)))
          (else
            (local.set $co (i32.load (i32.add (global.get $CHG) (i32.mul (local.get $i) (i32.const 16)))))
            (local.set $cd (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $i) (i32.const 1)) (i32.const 16))) (i32.const 8))))
            (local.set $cp (i32.load (i32.add (global.get $CHG) (i32.mul (i32.sub (local.get $i) (i32.const 1)) (i32.const 16)))))
            (if (i32.gt_u (i32.sub (local.get $co) (i32.add (local.get $cp) (local.get $cd))) (i32.const 6))
              (then (local.set $hunks (i32.add (local.get $hunks) (i32.const 1)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $bl)))
    (call $out_bytes (i32.const 0x300100) (i32.const 19))
    (call $out_int (local.get $n))
    (call $out_bytes (i32.const 0x300114) (i32.const 5))
    (call $out_int (local.get $m))
    (call $out_bytes (i32.const 0x300119) (i32.const 7))
    (call $out_int (local.get $hunks))
    (call $out_bytes (i32.const 0x300120) (i32.const 9))
    (call $out_int (local.get $deleted))
    (call $out_bytes (i32.const 0x300129) (i32.const 10))
    (call $out_int (local.get $inserted))
    (call $out_byte (i32.const 10))
    (local.set $h (i32.const 0))
    (block $cd
      (loop $cl
        (br_if $cd (i32.ge_u (local.get $h) (local.get $nc)))
        (local.set $last (local.get $h))
        (block $ed
          (loop $el
            (br_if $ed (i32.ge_u (i32.add (local.get $last) (i32.const 1)) (local.get $nc)))
            (local.set $co (i32.load (i32.add (global.get $CHG) (i32.mul (i32.add (local.get $last) (i32.const 1)) (i32.const 16)))))
            (local.set $cp (i32.load (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16)))))
            (local.set $cd (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16))) (i32.const 8))))
            (if (i32.gt_u (i32.sub (local.get $co) (i32.add (local.get $cp) (local.get $cd))) (i32.const 6))
              (then (br $ed)))
            (local.set $last (i32.add (local.get $last) (i32.const 1)))
            (br $el)))
        (local.set $co (i32.load (i32.add (global.get $CHG) (i32.mul (local.get $h) (i32.const 16)))))
        (local.set $cp (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $h) (i32.const 16))) (i32.const 4))))
        (local.set $oldStart (if (result i32) (i32.ge_u (local.get $co) (i32.const 3)) (then (i32.sub (local.get $co) (i32.const 3))) (else (i32.const 0))))
        (local.set $newStart (i32.sub (local.get $cp) (i32.sub (local.get $co) (local.get $oldStart))))
        (local.set $cd (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16))) (i32.const 8))))
        (local.set $ci (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16))) (i32.const 12))))
        (local.set $cp (i32.load (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16)))))
        (local.set $after (if (result i32) (i32.le_u (i32.sub (local.get $n) (i32.add (local.get $cp) (local.get $cd))) (i32.const 3))
          (then (i32.sub (local.get $n) (i32.add (local.get $cp) (local.get $cd)))) (else (i32.const 3))))
        (local.set $oldEnd (i32.add (i32.add (local.get $cp) (local.get $cd)) (local.get $after)))
        (local.set $newEnd (i32.add (i32.add (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $last) (i32.const 16))) (i32.const 4))) (local.get $ci)) (local.get $after)))
        (call $out_byte (i32.const 64))
        (call $out_byte (i32.const 32))
        (call $out_int (i32.add (local.get $oldStart) (i32.const 1)))
        (call $out_byte (i32.const 32))
        (call $out_int (i32.sub (local.get $oldEnd) (local.get $oldStart)))
        (call $out_byte (i32.const 32))
        (call $out_int (i32.add (local.get $newStart) (i32.const 1)))
        (call $out_byte (i32.const 32))
        (call $out_int (i32.sub (local.get $newEnd) (local.get $newStart)))
        (call $out_byte (i32.const 10))
        (local.set $at (local.get $oldStart))
        (local.set $c (local.get $h))
        (block $hd
          (loop $hl
            (br_if $hd (i32.gt_u (local.get $c) (local.get $last)))
            (local.set $co (i32.load (i32.add (global.get $CHG) (i32.mul (local.get $c) (i32.const 16)))))
            (local.set $cp (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $c) (i32.const 16))) (i32.const 4))))
            (local.set $cd (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $c) (i32.const 16))) (i32.const 8))))
            (local.set $ci (i32.load (i32.add (i32.add (global.get $CHG) (i32.mul (local.get $c) (i32.const 16))) (i32.const 12))))
            (block $kd2
              (loop $kl2
                (br_if $kd2 (i32.ge_u (local.get $at) (local.get $co)))
                (call $write_line (i32.const 61) (i32.load (i32.add (global.get $AID) (i32.mul (local.get $at) (i32.const 4)))))
                (local.set $at (i32.add (local.get $at) (i32.const 1)))
                (br $kl2)))
            (local.set $t (i32.const 0))
            (block $dd2
              (loop $dl2
                (br_if $dd2 (i32.ge_u (local.get $t) (local.get $cd)))
                (call $write_line (i32.const 45) (i32.load (i32.add (global.get $AID) (i32.mul (i32.add (local.get $co) (local.get $t)) (i32.const 4)))))
                (local.set $t (i32.add (local.get $t) (i32.const 1)))
                (br $dl2)))
            (local.set $t (i32.const 0))
            (block $id2
              (loop $il2
                (br_if $id2 (i32.ge_u (local.get $t) (local.get $ci)))
                (call $write_line (i32.const 43) (i32.load (i32.add (global.get $BID) (i32.mul (i32.add (local.get $cp) (local.get $t)) (i32.const 4)))))
                (local.set $t (i32.add (local.get $t) (i32.const 1)))
                (br $il2)))
            (local.set $at (i32.add (local.get $co) (local.get $cd)))
            (local.set $c (i32.add (local.get $c) (i32.const 1)))
            (br $hl)))
        (block $td
          (loop $tl
            (br_if $td (i32.ge_u (local.get $at) (local.get $oldEnd)))
            (call $write_line (i32.const 61) (i32.load (i32.add (global.get $AID) (i32.mul (local.get $at) (i32.const 4)))))
            (local.set $at (i32.add (local.get $at) (i32.const 1)))
            (br $tl)))
        (local.set $h (i32.add (local.get $last) (i32.const 1)))
        (br $cl)))
    (if (global.get $g_outBad) (then (return (i32.const -1))))
    (global.get $g_outPos))

  ;; ---- helpers for the driver ----
  (func $append_runs (param $src i32) (param $count i32) (param $dst i32) (param $dstCount i32) (result i32)
    (local $i i32) (local $k i32) (local $c i32)
    (local.set $i (i32.const 0))
    (block $d
      (loop $l
        (br_if $d (i32.ge_u (local.get $i) (local.get $count)))
        (local.set $k (i32.load (i32.add (local.get $src) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $c (i32.load (i32.add (i32.add (local.get $src) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4))))
        (if (i32.and (i32.gt_u (local.get $dstCount) (i32.const 0))
              (i32.eq (i32.load (i32.add (local.get $dst) (i32.mul (i32.sub (local.get $dstCount) (i32.const 1)) (i32.const 8)))) (local.get $k)))
          (then
            (i32.store (i32.add (i32.add (local.get $dst) (i32.mul (i32.sub (local.get $dstCount) (i32.const 1)) (i32.const 8))) (i32.const 4))
              (i32.add (i32.load (i32.add (i32.add (local.get $dst) (i32.mul (i32.sub (local.get $dstCount) (i32.const 1)) (i32.const 8))) (i32.const 4))) (local.get $c))))
          (else
            (if (i32.ge_u (local.get $dstCount) (global.get $RUN_CAP)) (then (return (i32.const -1))))
            (i32.store (i32.add (local.get $dst) (i32.mul (local.get $dstCount) (i32.const 8))) (local.get $k))
            (i32.store (i32.add (i32.add (local.get $dst) (i32.mul (local.get $dstCount) (i32.const 8))) (i32.const 4)) (local.get $c))
            (local.set $dstCount (i32.add (local.get $dstCount) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (local.get $dstCount))
  (func $runs_d (param $runs i32) (param $count i32) (result i32)
    (local $i i32) (local $d i32) (local $k i32) (local $c i32)
    (local.set $i (i32.const 0)) (local.set $d (i32.const 0))
    (block $dd
      (loop $ll
        (br_if $dd (i32.ge_u (local.get $i) (local.get $count)))
        (local.set $k (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $c (i32.load (i32.add (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4))))
        (if (i32.ne (local.get $k) (i32.const 0)) (then (local.set $d (i32.add (local.get $d) (local.get $c)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $ll)))
    (local.get $d))
  ;; Kd[d] = seed-path diagonal after d edits; returns (minKd, maxKd).
  (func $build_kd (param $runs i32) (param $count i32) (result i32 i32)
    (local $d i32) (local $k i32) (local $i i32) (local $kind i32) (local $cnt i32) (local $t i32)
    (local $minK i32) (local $maxK i32)
    (local.set $d (i32.const 0)) (local.set $k (i32.const 0))
    (local.set $minK (i32.const 0)) (local.set $maxK (i32.const 0))
    (i32.store (global.get $KD) (i32.const 0))
    (local.set $i (i32.const 0))
    (block $dd
      (loop $ll
        (br_if $dd (i32.ge_u (local.get $i) (local.get $count)))
        (local.set $kind (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $cnt (i32.load (i32.add (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4))))
        (if (i32.eq (local.get $kind) (i32.const 1))
          (then
            (local.set $t (i32.const 0))
            (block $td
              (loop $tl
                (br_if $td (i32.ge_u (local.get $t) (local.get $cnt)))
                (local.set $d (i32.add (local.get $d) (i32.const 1)))
                (local.set $k (i32.add (local.get $k) (i32.const 1)))
                (i32.store (i32.add (global.get $KD) (i32.mul (local.get $d) (i32.const 4))) (local.get $k))
                (if (i32.gt_s (local.get $k) (local.get $maxK)) (then (local.set $maxK (local.get $k))))
                (local.set $t (i32.add (local.get $t) (i32.const 1)))
                (br $tl)))))
        (if (i32.eq (local.get $kind) (i32.const 2))
          (then
            (local.set $t (i32.const 0))
            (block $td2
              (loop $tl2
                (br_if $td2 (i32.ge_u (local.get $t) (local.get $cnt)))
                (local.set $d (i32.add (local.get $d) (i32.const 1)))
                (local.set $k (i32.sub (local.get $k) (i32.const 1)))
                (i32.store (i32.add (global.get $KD) (i32.mul (local.get $d) (i32.const 4))) (local.get $k))
                (if (i32.lt_s (local.get $k) (local.get $minK)) (then (local.set $minK (local.get $k))))
                (local.set $t (i32.add (local.get $t) (i32.const 1)))
                (br $tl2)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $ll)))
    (local.get $minK) (local.get $maxK))


  ;; ---- independent minimal-D check (F2 fix) ----
  ;; Bit-parallel LCS (Crochemore / Allison-Dix): Dmin = n+m-2*LCS, computed
  ;; with O((nP/64)*nT) 64-bit ops, INDEPENDENT of the seed/chain/banded path.
  ;; P is the shorter middle sequence, T the longer; S[c] masks live in the
  ;; NODES region (dead at this point: gap Myers done, banded not started).
  ;; Scratch reuses dead regions: CNT CHAIN, START SEED, POS FWD, CURSOR
  ;; ITAB, MASKIDX/STAMP GTAB, DVEC GRUN. Returns Dmin, or -1 if the masks
  ;; would not fit in NODES, or -2 if the popcount threshold proves
  ;; Dmin < dSeed early.
  (func $lcs_d (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (param $dSeed i32) (result i32)
    (local $nn i32) (local $mm i32) (local $nP i32) (local $nT i32) (local $pPtr i32) (local $tPtr i32)
    (local $nIds i32) (local $W i32) (local $i i32) (local $id i32) (local $slot i32)
    (local $thresh i32) (local $t i32) (local $w i32)
    (local $s i64) (local $d i64) (local $u i64) (local $dsh i64)
    (local $t1 i64) (local $diff i64) (local $nd i64)
    (local $carry i32) (local $carryNext i32) (local $borrow i64) (local $br1 i64) (local $br2 i64)
    (local $sMask i32) (local $lastMask i64) (local $pc i32) (local $k i32) (local $p i32)
    (local.set $nn (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $mm (i32.sub (local.get $b1) (local.get $b0)))
    (local.set $nIds (global.get $g_nextId))
    (if (i32.le_u (local.get $nn) (local.get $mm))
      (then
        (local.set $nP (local.get $nn)) (local.set $nT (local.get $mm))
        (local.set $pPtr (i32.add (global.get $AID) (i32.mul (local.get $a0) (i32.const 4))))
        (local.set $tPtr (i32.add (global.get $BID) (i32.mul (local.get $b0) (i32.const 4)))))
      (else
        (local.set $nP (local.get $mm)) (local.set $nT (local.get $nn))
        (local.set $pPtr (i32.add (global.get $BID) (i32.mul (local.get $b0) (i32.const 4))))
        (local.set $tPtr (i32.add (global.get $AID) (i32.mul (local.get $a0) (i32.const 4))))))
    (if (i32.eqz (local.get $nP)) (then (return (local.get $nT))))
    (if (i32.eqz (local.get $nT)) (then (return (local.get $nP))))
    (local.set $W (i32.shr_u (i32.add (local.get $nP) (i32.const 63)) (i32.const 6)))
    ;; mask memory guard: worst case (nT+1) masks of W words in NODES
    (if (i32.gt_u (i32.mul (i32.add (local.get $nT) (i32.const 1)) (i32.mul (local.get $W) (i32.const 8)))
                  (i32.sub (global.get $OUT) (global.get $NODES)))
      (then (return (i32.const -1))))
    (local.set $thresh (i32.shr_u (i32.sub (i32.add (local.get $nP) (local.get $nT)) (local.get $dSeed)) (i32.const 1)))
    (local.set $lastMask (if (result i64) (i32.eqz (i32.and (local.get $nP) (i32.const 63)))
      (then (i64.const -1))
      (else (i64.sub (i64.shl (i64.const 1) (i64.extend_i32_u (i32.and (local.get $nP) (i32.const 63)))) (i64.const 1)))))
    ;; CNT (CHAIN) = 0; count P ids
    (memory.fill (global.get $CHAIN) (i32.const 0) (i32.mul (local.get $nIds) (i32.const 4)))
    (local.set $i (i32.const 0))
    (block $d1 (loop $l1
      (br_if $d1 (i32.ge_u (local.get $i) (local.get $nP)))
      (local.set $id (i32.load (i32.add (local.get $pPtr) (i32.mul (local.get $i) (i32.const 4)))))
      (i32.store (i32.add (global.get $CHAIN) (i32.mul (local.get $id) (i32.const 4)))
        (i32.add (i32.load (i32.add (global.get $CHAIN) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $l1)))
    ;; START (SEED) = prefix sums of CNT; CURSOR (ITAB) = copy of START
    (local.set $i (i32.const 0))
    (local.set $p (i32.const 0))
    (block $d2 (loop $l2
      (br_if $d2 (i32.ge_u (local.get $i) (local.get $nIds)))
      (i32.store (i32.add (global.get $SEED) (i32.mul (local.get $i) (i32.const 4))) (local.get $p))
      (i32.store (i32.add (global.get $ITAB) (i32.mul (local.get $i) (i32.const 4))) (local.get $p))
      (local.set $p (i32.add (local.get $p) (i32.load (i32.add (global.get $CHAIN) (i32.mul (local.get $i) (i32.const 4))))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $l2)))
    ;; POS (FWD) grouped by id
    (local.set $i (i32.const 0))
    (block $d3 (loop $l3
      (br_if $d3 (i32.ge_u (local.get $i) (local.get $nP)))
      (local.set $id (i32.load (i32.add (local.get $pPtr) (i32.mul (local.get $i) (i32.const 4)))))
      (local.set $p (i32.load (i32.add (global.get $ITAB) (i32.mul (local.get $id) (i32.const 4)))))
      (i32.store (i32.add (global.get $FWD) (i32.mul (local.get $p) (i32.const 4))) (local.get $i))
      (i32.store (i32.add (global.get $ITAB) (i32.mul (local.get $id) (i32.const 4))) (i32.add (local.get $p) (i32.const 1)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $l3)))
    ;; STAMP (GTAB+0x60000) = 0; zero mask slot 0; slot counter starts at 1
    (memory.fill (i32.add (global.get $GTAB) (i32.const 0x60000)) (i32.const 0) (i32.mul (local.get $nIds) (i32.const 4)))
    (memory.fill (global.get $NODES) (i32.const 0) (i32.mul (local.get $W) (i32.const 8)))
    (local.set $slot (i32.const 1))
    ;; build masks lazily over T; MASKIDX at GTAB+0
    (local.set $t (i32.const 0))
    (block $d4 (loop $l4
      (br_if $d4 (i32.ge_u (local.get $t) (local.get $nT)))
      (local.set $id (i32.load (i32.add (local.get $tPtr) (i32.mul (local.get $t) (i32.const 4)))))
      (if (i32.eqz (i32.load (i32.add (i32.add (global.get $GTAB) (i32.const 0x60000)) (i32.mul (local.get $id) (i32.const 4)))))
        (then
          (i32.store (i32.add (i32.add (global.get $GTAB) (i32.const 0x60000)) (i32.mul (local.get $id) (i32.const 4))) (i32.const 1))
          (if (i32.eqz (i32.load (i32.add (global.get $CHAIN) (i32.mul (local.get $id) (i32.const 4)))))
            (then (i32.store (i32.add (global.get $GTAB) (i32.mul (local.get $id) (i32.const 4))) (i32.const 0)))
            (else
              (i32.store (i32.add (global.get $GTAB) (i32.mul (local.get $id) (i32.const 4))) (local.get $slot))
              (local.set $sMask (i32.add (global.get $NODES) (i32.mul (local.get $slot) (i32.mul (local.get $W) (i32.const 8)))))
              (memory.fill (local.get $sMask) (i32.const 0) (i32.mul (local.get $W) (i32.const 8)))
              (local.set $k (i32.load (i32.add (global.get $SEED) (i32.mul (local.get $id) (i32.const 4)))))
              (local.set $p (i32.add (local.get $k) (i32.load (i32.add (global.get $CHAIN) (i32.mul (local.get $id) (i32.const 4))))))
              (block $d5 (loop $l5
                (br_if $d5 (i32.ge_u (local.get $k) (local.get $p)))
                (local.set $i (i32.load (i32.add (global.get $FWD) (i32.mul (local.get $k) (i32.const 4)))))
                (local.set $w (i32.shr_u (local.get $i) (i32.const 6)))
                (i64.store (i32.add (local.get $sMask) (i32.mul (local.get $w) (i32.const 8)))
                  (i64.or (i64.load (i32.add (local.get $sMask) (i32.mul (local.get $w) (i32.const 8))))
                          (i64.shl (i64.const 1) (i64.extend_i32_u (i32.and (local.get $i) (i32.const 63))))))
                (local.set $k (i32.add (local.get $k) (i32.const 1)))
                (br $l5)))
              (local.set $slot (i32.add (local.get $slot) (i32.const 1)))))))
      (local.set $t (i32.add (local.get $t) (i32.const 1)))
      (br $l4)))
    ;; DP over T; DVEC at GRUN
    (memory.fill (global.get $GRUN) (i32.const 0) (i32.mul (local.get $W) (i32.const 8)))
    (local.set $t (i32.const 0))
    (block $d6 (loop $l6
      (br_if $d6 (i32.ge_u (local.get $t) (local.get $nT)))
      (local.set $id (i32.load (i32.add (local.get $tPtr) (i32.mul (local.get $t) (i32.const 4)))))
      (local.set $sMask (i32.add (global.get $NODES)
        (i32.mul (i32.load (i32.add (global.get $GTAB) (i32.mul (local.get $id) (i32.const 4))))
                 (i32.mul (local.get $W) (i32.const 8)))))
      (local.set $carry (i32.const 0))
      (local.set $borrow (i64.const 0))
      (local.set $w (i32.const 0))
      (block $d7 (loop $l7
        (br_if $d7 (i32.ge_u (local.get $w) (local.get $W)))
        (local.set $s (i64.load (i32.add (local.get $sMask) (i32.mul (local.get $w) (i32.const 8)))))
        (local.set $d (i64.load (i32.add (global.get $GRUN) (i32.mul (local.get $w) (i32.const 8)))))
        (local.set $u (i64.or (local.get $s) (local.get $d)))
        (local.set $carryNext (i32.wrap_i64 (i64.shr_u (local.get $d) (i64.const 63))))
        (local.set $dsh (i64.or (i64.shl (local.get $d) (i64.const 1)) (i64.extend_i32_u (local.get $carry))))
        (if (i32.eqz (local.get $w)) (then (local.set $dsh (i64.or (local.get $dsh) (i64.const 1)))))
        (local.set $t1 (i64.sub (local.get $u) (local.get $dsh)))
        (local.set $br1 (if (result i64) (i64.lt_u (local.get $u) (local.get $dsh)) (then (i64.const 1)) (else (i64.const 0))))
        (local.set $diff (i64.sub (local.get $t1) (local.get $borrow)))
        (local.set $br2 (if (result i64) (i64.lt_u (local.get $t1) (local.get $borrow)) (then (i64.const 1)) (else (i64.const 0))))
        (local.set $borrow (i64.or (local.get $br1) (local.get $br2)))
        (local.set $nd (i64.and (local.get $u) (i64.xor (local.get $diff) (i64.const -1))))
        (if (i32.eq (local.get $w) (i32.sub (local.get $W) (i32.const 1)))
          (then (local.set $nd (i64.and (local.get $nd) (local.get $lastMask)))))
        (i64.store (i32.add (global.get $GRUN) (i32.mul (local.get $w) (i32.const 8))) (local.get $nd))
        (local.set $carry (local.get $carryNext))
        (local.set $w (i32.add (local.get $w) (i32.const 1)))
        (br $l7)))
      ;; early exit every 512 chars: LCS already past the threshold proves Dmin < dSeed
      (if (i32.eqz (i32.and (i32.add (local.get $t) (i32.const 1)) (i32.const 511)))
        (then
          (local.set $pc (i32.const 0))
          (local.set $w (i32.const 0))
          (block $d8 (loop $l8
            (br_if $d8 (i32.ge_u (local.get $w) (local.get $W)))
            (local.set $pc (i32.add (local.get $pc) (i32.wrap_i64 (i64.popcnt (i64.load (i32.add (global.get $GRUN) (i32.mul (local.get $w) (i32.const 8))))))))
            (local.set $w (i32.add (local.get $w) (i32.const 1)))
            (br $l8)))
          (if (i32.gt_s (local.get $pc) (local.get $thresh)) (then (return (i32.const -2))))))
      (local.set $t (i32.add (local.get $t) (i32.const 1)))
      (br $l6)))
    (local.set $pc (i32.const 0))
    (local.set $w (i32.const 0))
    (block $d9 (loop $l9
      (br_if $d9 (i32.ge_u (local.get $w) (local.get $W)))
      (local.set $pc (i32.add (local.get $pc) (i32.wrap_i64 (i64.popcnt (i64.load (i32.add (global.get $GRUN) (i32.mul (local.get $w) (i32.const 8))))))))
      (local.set $w (i32.add (local.get $w) (i32.const 1)))
      (br $l9)))
    (i32.sub (i32.add (local.get $nP) (local.get $nT)) (i32.mul (local.get $pc) (i32.const 2))))

  ;; Compare two run lists (op,len pairs); 1 if identical, else 0.
  (func $runs_equal (param $a i32) (param $b i32) (param $n i32) (result i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $d (loop $l
      (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
      (if (i32.or (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 8))))
                          (i32.load (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 8)))))
                  (i32.ne (i32.load (i32.add (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4)))
                          (i32.load (i32.add (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 8))) (i32.const 4)))))
        (then (return (i32.const 0))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $l)))
    (i32.const 1))

  ;; Full exact Myers into MRUN (shared by every fallback path in $solve_middle).
  (func $full_myers (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (param $maxEdit i32) (result i32)
    (global.set $g_runsCap (i32.const 16000))
    (call $myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)
      (i32.const 0) (i32.const 0) (i32.const 0) (local.get $maxEdit)
      (i32.const 1) (i32.add (i32.mul (local.get $maxEdit) (i32.const 2)) (i32.const 1)) (global.get $MRUN)))

  ;; Middle pipeline: seeds -> chain -> seed path -> INDEPENDENT D check ->
  ;; banded Myers (fallback full Myers).
  ;; Writes middle runs to MRUN; returns run count, or -1.
  ;; $g_dbgFb codes: 0 banded-ok, 1 banded-fail (banded -1 or dBand != dSeed),
  ;; 2 D-check mismatch (dLcs != dSeed), 3 no-seeds, 4 chain-fail,
  ;; 5 seed overflow, 6 D-check skipped (mask memory), 7 KD cap,
  ;; 8 band-width disagreement (narrow vs wide repair differ).
  (func $solve_middle (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (result i32)
    (local $nn i32) (local $mm i32) (local $ns i32) (local $clen i32)
    (local $srunCount i32) (local $dSeed i32) (local $dLcs i32) (local $minK i32) (local $maxK i32)
    (local $ai i32) (local $bi i32) (local $ci i32) (local $si i32) (local $sj i32)
    (local $gapRuns i32) (local $mrunCount i32) (local $mrunCount2 i32) (local $dBand i32)
    (local $maxEdit i32) (local $off i32) (local $vlo i32) (local $vhi i32) (local $K i32) (local $gapEdit i32)
    (local.set $K (global.get $SEED_K))
    (local.set $nn (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $mm (i32.sub (local.get $b1) (local.get $b0)))
    (local.set $maxEdit (i32.add (local.get $nn) (local.get $mm)))
    (global.set $g_dbgSeed (i32.const -1))
    (global.set $g_dbgLcs (i32.const -1))
    (global.set $g_dbgFb (i32.const -1))
    (local.set $ns (call $build_seeds (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)))
    (if (i32.lt_s (local.get $ns) (i32.const 0))
      (then
        (global.set $g_dbgFb (i32.const 5))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (if (i32.eqz (local.get $ns))
      (then
        (global.set $g_dbgFb (i32.const 3))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (local.set $clen (call $chain (local.get $ns) (local.get $mm) (i32.const 1)))
    (if (i32.lt_s (local.get $clen) (i32.const 0))
      (then
        ;; Strict reconstruction failed (see $chain note): retry relaxed
        ;; instead of paying for a full Myers. The relaxed scan always
        ;; finds the true LEX-MIN longest chain.
        (local.set $clen (call $chain (local.get $ns) (local.get $mm) (i32.const 0)))
        (if (i32.lt_s (local.get $clen) (i32.const 0))
          (then
            (global.set $g_dbgFb (i32.const 4))
            (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))))
    (local.set $srunCount (i32.const 0))
    (local.set $ai (i32.const 0))
    (local.set $bi (i32.const 0))
    (local.set $ci (i32.const 0))
    (block $cd2
      (loop $cl2
        (br_if $cd2 (i32.ge_u (local.get $ci) (local.get $clen)))
        (local.set $si (i32.load (i32.add (global.get $CHAIN) (i32.mul (local.get $ci) (i32.const 8)))))
        (local.set $sj (i32.load (i32.add (i32.add (global.get $CHAIN) (i32.mul (local.get $ci) (i32.const 8))) (i32.const 4))))
        (if (i32.or (i32.gt_u (local.get $si) (local.get $ai)) (i32.gt_u (local.get $sj) (local.get $bi)))
          (then
            (local.set $gapEdit (i32.add (i32.sub (local.get $si) (local.get $ai)) (i32.sub (local.get $sj) (local.get $bi))))
            (global.set $g_runsCap (i32.const 16000))
            (local.set $gapRuns (call $myers
              (i32.add (local.get $a0) (local.get $ai)) (i32.add (local.get $a0) (local.get $si))
              (i32.add (local.get $b0) (local.get $bi)) (i32.add (local.get $b0) (local.get $sj))
              (i32.const 0) (i32.const 0) (i32.const 0) (local.get $gapEdit)
              (i32.const 1) (i32.add (i32.mul (local.get $gapEdit) (i32.const 2)) (i32.const 1))
              (global.get $GRUN)))
            (if (i32.lt_s (local.get $gapRuns) (i32.const 0)) (then (return (i32.const -1))))
            (local.set $srunCount (call $append_runs (global.get $GRUN) (local.get $gapRuns) (global.get $SRUN) (local.get $srunCount)))
            (if (i32.lt_s (local.get $srunCount) (i32.const 0)) (then (return (i32.const -1))))))
        (i32.store (global.get $GRUN) (i32.const 0))
        (i32.store (i32.add (global.get $GRUN) (i32.const 4)) (local.get $K))
        (local.set $srunCount (call $append_runs (global.get $GRUN) (i32.const 1) (global.get $SRUN) (local.get $srunCount)))
        (if (i32.lt_s (local.get $srunCount) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $ai (i32.add (local.get $si) (local.get $K)))
        (local.set $bi (i32.add (local.get $sj) (local.get $K)))
        (local.set $ci (i32.add (local.get $ci) (i32.const 1)))
        (br $cl2)))
    (if (i32.or (i32.lt_u (local.get $ai) (local.get $nn)) (i32.lt_u (local.get $bi) (local.get $mm)))
      (then
        (local.set $gapEdit (i32.add (i32.sub (local.get $nn) (local.get $ai)) (i32.sub (local.get $mm) (local.get $bi))))
        (global.set $g_runsCap (i32.const 16000))
        (local.set $gapRuns (call $myers
          (i32.add (local.get $a0) (local.get $ai)) (local.get $a1)
          (i32.add (local.get $b0) (local.get $bi)) (local.get $b1)
          (i32.const 0) (i32.const 0) (i32.const 0) (local.get $gapEdit)
          (i32.const 1) (i32.add (i32.mul (local.get $gapEdit) (i32.const 2)) (i32.const 1))
          (global.get $GRUN)))
        (if (i32.lt_s (local.get $gapRuns) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $srunCount (call $append_runs (global.get $GRUN) (local.get $gapRuns) (global.get $SRUN) (local.get $srunCount)))
        (if (i32.lt_s (local.get $srunCount) (i32.const 0)) (then (return (i32.const -1))))))
    (local.set $dSeed (call $runs_d (global.get $SRUN) (local.get $srunCount)))
    (global.set $g_dbgSeed (local.get $dSeed))
    ;; ---- F2 fix: verify the seed path's D against an INDEPENDENT minimal
    ;; D (bit-parallel LCS). The old check (dBand == dSeed) compared the
    ;; banded repair against the seed path itself, so a suboptimal seed path
    ;; whose minimum inside the band equalled it was never caught. A seed
    ;; path is minimal iff its D equals the true minimal D; anything else
    ;; falls back to full Myers, which is exact.
    (local.set $dLcs (call $lcs_d (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $dSeed)))
    (if (i32.eq (local.get $dLcs) (i32.const -1))
      (then
        (global.set $g_dbgFb (i32.const 6))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (global.set $g_dbgLcs (local.get $dLcs))
    (if (i32.ne (local.get $dLcs) (local.get $dSeed))
      (then
        (global.set $g_dbgFb (i32.const 2))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    ;; KD cap guard: $build_kd writes dSeed+1 entries; past $KD_CAP it
    ;; would spill into VNODE.
    (if (i32.ge_u (local.get $dSeed) (global.get $KD_CAP))
      (then
        (global.set $g_dbgFb (i32.const 7))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (call $build_kd (global.get $SRUN) (local.get $srunCount))
    (local.set $maxK) (local.set $minK)
    (local.set $off (i32.add (local.get $maxEdit) (i32.const 1)))
    ;; The VNODE window must cover the WIDE band: both repairs share it.
    (local.set $vlo (i32.sub (i32.add (local.get $off) (local.get $minK)) (i32.add (global.get $BAND_W2) (i32.const 1))))
    (local.set $vhi (i32.add (i32.add (local.get $off) (local.get $maxK)) (i32.add (global.get $BAND_W2) (i32.const 1))))
    ;; ---- Two-width banded repair (same-D-different-script guard) ----
    ;; A banded repair equals the vendor greedy script iff the greedy path
    ;; stays inside the band: clipping only ever shrinks the losing
    ;; predecessor, so it cannot flip an argmax on the path. The greedy
    ;; path usually stays within +-4 of the seed path, but one fuzz case
    ;; drifted to 42, outside the +-32 band, and produced a different
    ;; minimal-D script (same D, same hunks, one hunk boundary shifted).
    ;; So the repair runs at TWO widths (32 and 256) and the scripts must
    ;; agree exactly; any disagreement falls back to full Myers. The
    ;; remaining hole (greedy outside BOTH bands with both repairs agreeing
    ;; on the same wrong script) was not observed in 840+ cases; the
    ;; largest drift seen is 42 against the 256 width.
    (global.set $g_bandW (global.get $BAND_W))
    (global.set $g_runsCap (i32.const 16000))
    (local.set $mrunCount (call $myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)
      (global.get $KD) (i32.add (local.get $dSeed) (i32.const 1)) (i32.const 1) (i32.add (local.get $dSeed) (i32.const 128))
      (local.get $vlo) (local.get $vhi) (global.get $MRUN)))
    (if (i32.lt_s (local.get $mrunCount) (i32.const 0))
      (then
        (global.set $g_dbgFb (i32.const 1))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (local.set $dBand (call $runs_d (global.get $MRUN) (local.get $mrunCount)))
    (if (i32.ne (local.get $dBand) (local.get $dSeed))
      (then
        (global.set $g_dbgFb (i32.const 1))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    ;; Stash the narrow script in FRUN (free until $solve_core builds the
    ;; final runs there) and repair again at the wide width.
    (memory.copy (global.get $FRUN) (global.get $MRUN) (i32.mul (local.get $mrunCount) (i32.const 8)))
    (global.set $g_bandW (global.get $BAND_W2))
    (global.set $g_runsCap (i32.const 16000))
    (local.set $mrunCount2 (call $myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)
      (global.get $KD) (i32.add (local.get $dSeed) (i32.const 1)) (i32.const 1) (i32.add (local.get $dSeed) (i32.const 128))
      (local.get $vlo) (local.get $vhi) (global.get $MRUN)))
    (global.set $g_bandW (global.get $BAND_W))
    (if (i32.lt_s (local.get $mrunCount2) (i32.const 0))
      (then
        (global.set $g_dbgFb (i32.const 1))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (local.set $dBand (call $runs_d (global.get $MRUN) (local.get $mrunCount2)))
    (if (i32.ne (local.get $dBand) (local.get $dSeed))
      (then
        (global.set $g_dbgFb (i32.const 1))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (if (i32.or (i32.ne (local.get $mrunCount2) (local.get $mrunCount))
                (i32.eqz (call $runs_equal (global.get $MRUN) (global.get $FRUN) (local.get $mrunCount))))
      (then
        (global.set $g_dbgFb (i32.const 8))
        (return (call $full_myers (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1) (local.get $maxEdit)))))
    (global.set $g_dbgFb (i32.const 0))
    (local.get $mrunCount))

  ;; Core driver: BUFA/BUFB hold the texts ($g_aLen/$g_bLen). Returns patch length, or -1/-2.
  (func $solve_core (result i32)
    (local $n i32) (local $m i32) (local $prefix i32) (local $suffix i32)
    (local $a0 i32) (local $a1 i32) (local $b0 i32) (local $b1 i32) (local $nn i32) (local $mm i32)
    (local $mrunCount i32) (local $frunCount i32)
    (memory.fill (global.get $ITAB) (i32.const 0xFF) (i32.const 2097152))
    (global.set $g_nextId (i32.const 0))
    (global.set $g_outBad (i32.const 0))
    (global.set $g_dbgSeed (i32.const -1))
    (global.set $g_dbgLcs (i32.const -1))
    (global.set $g_dbgFb (i32.const -1))
    (local.set $n (call $intern (global.get $BUFA) (global.get $g_aLen) (i32.const 0) (global.get $AID)))
    (local.set $m (call $intern (global.get $BUFB) (global.get $g_bLen) (i32.const 1) (global.get $BID)))
    ;; Intern failure (line-id / LTAB / ITAB cap) -> JS floor via solve.js.
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (i32.const -2))))
    (if (i32.lt_s (local.get $m) (i32.const 0)) (then (return (i32.const -2))))
    (global.set $g_n (local.get $n))
    (global.set $g_m (local.get $m))
    (local.set $prefix (i32.const 0))
    (block $pd
      (loop $pl
        (br_if $pd (i32.or (i32.ge_u (local.get $prefix) (local.get $n)) (i32.ge_u (local.get $prefix) (local.get $m))))
        (br_if $pd (i32.ne (i32.load (i32.add (global.get $AID) (i32.mul (local.get $prefix) (i32.const 4)))) (i32.load (i32.add (global.get $BID) (i32.mul (local.get $prefix) (i32.const 4))))))
        (local.set $prefix (i32.add (local.get $prefix) (i32.const 1)))
        (br $pl)))
    (local.set $suffix (i32.const 0))
    (block $sd2
      (loop $sl2
        (br_if $sd2 (i32.or (i32.ge_u (local.get $suffix) (i32.sub (local.get $n) (local.get $prefix))) (i32.ge_u (local.get $suffix) (i32.sub (local.get $m) (local.get $prefix)))))
        (br_if $sd2 (i32.ne
          (i32.load (i32.add (global.get $AID) (i32.mul (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $suffix)) (i32.const 4))))
          (i32.load (i32.add (global.get $BID) (i32.mul (i32.sub (i32.sub (local.get $m) (i32.const 1)) (local.get $suffix)) (i32.const 4))))))
        (local.set $suffix (i32.add (local.get $suffix) (i32.const 1)))
        (br $sl2)))
    (local.set $a0 (local.get $prefix))
    (local.set $a1 (i32.sub (local.get $n) (local.get $suffix)))
    (local.set $b0 (local.get $prefix))
    (local.set $b1 (i32.sub (local.get $m) (local.get $suffix)))
    (local.set $nn (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $mm (i32.sub (local.get $b1) (local.get $b0)))
    (if (i32.and (i32.eqz (local.get $nn)) (i32.eqz (local.get $mm)))
      (then
        (i32.store (global.get $MRUN) (i32.const 0))
        (i32.store (i32.add (global.get $MRUN) (i32.const 4)) (local.get $n))
        (local.set $mrunCount (i32.const 1)))
      (else
        (if (i32.eqz (local.get $nn))
          (then
            (i32.store (global.get $MRUN) (i32.const 2))
            (i32.store (i32.add (global.get $MRUN) (i32.const 4)) (local.get $mm))
            (local.set $mrunCount (i32.const 1)))
          (else
            (if (i32.eqz (local.get $mm))
              (then
                (i32.store (global.get $MRUN) (i32.const 1))
                (i32.store (i32.add (global.get $MRUN) (i32.const 4)) (local.get $nn))
                (local.set $mrunCount (i32.const 1)))
              (else
                (local.set $mrunCount (call $solve_middle (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)))
                (if (i32.lt_s (local.get $mrunCount) (i32.const 0)) (then (return (i32.const -2))))))))))
    (local.set $frunCount (i32.const 0))
    (if (i32.gt_u (local.get $prefix) (i32.const 0))
      (then
        (i32.store (global.get $GRUN) (i32.const 0))
        (i32.store (i32.add (global.get $GRUN) (i32.const 4)) (local.get $prefix))
        (local.set $frunCount (call $append_runs (global.get $GRUN) (i32.const 1) (global.get $FRUN) (local.get $frunCount)))
        (if (i32.lt_s (local.get $frunCount) (i32.const 0)) (then (return (i32.const -2))))))
    (local.set $frunCount (call $append_runs (global.get $MRUN) (local.get $mrunCount) (global.get $FRUN) (local.get $frunCount)))
    (if (i32.lt_s (local.get $frunCount) (i32.const 0)) (then (return (i32.const -2))))
    (if (i32.gt_u (local.get $suffix) (i32.const 0))
      (then
        (i32.store (global.get $GRUN) (i32.const 0))
        (i32.store (i32.add (global.get $GRUN) (i32.const 4)) (local.get $suffix))
        (local.set $frunCount (call $append_runs (global.get $GRUN) (i32.const 1) (global.get $FRUN) (local.get $frunCount)))
        (if (i32.lt_s (local.get $frunCount) (i32.const 0)) (then (return (i32.const -2))))))
    (global.set $g_outPos (i32.const 0))
    (call $emit (global.get $FRUN) (local.get $frunCount) (local.get $n) (local.get $m)))

  (func (export "run_json") (param $ptr i32) (param $len i32) (result i32)
    (if (i32.ne (call $parse_json (local.get $ptr) (local.get $len)) (i32.const 0)) (then (return (i32.const -1))))
    (call $solve_core))
  (func (export "run_texts") (param $aPtr i32) (param $aLen i32) (param $bPtr i32) (param $bLen i32) (result i32)
    ;; F1 guard: the texts must fit BUFA/BUFB; -3 tells solve.js to use the JS floor.
    (if (i32.or (i32.gt_u (local.get $aLen) (global.get $BUF_CAP)) (i32.gt_u (local.get $bLen) (global.get $BUF_CAP)))
      (then (return (i32.const -3))))
    (if (i32.ne (local.get $aPtr) (global.get $BUFA)) (then (memory.copy (global.get $BUFA) (local.get $aPtr) (local.get $aLen))))
    (if (i32.ne (local.get $bPtr) (global.get $BUFB)) (then (memory.copy (global.get $BUFB) (local.get $bPtr) (local.get $bLen))))
    (global.set $g_aLen (local.get $aLen))
    (global.set $g_bLen (local.get $bLen))
    (call $solve_core))
  (func (export "dbg") (result i32 i32 i32)
    (global.get $g_dbgSeed) (global.get $g_dbgLcs) (global.get $g_dbgFb))
  (func (export "out_ptr") (result i32) (global.get $OUT))
  (func (export "in_ptr") (result i32) (global.get $INPUT))
  (func (export "bufa_ptr") (result i32) (global.get $BUFA))
  (func (export "bufb_ptr") (result i32) (global.get $BUFB))
)
