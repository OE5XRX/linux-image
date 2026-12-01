#!/bin/sh
# OE5XRX audio okay-gate self-check (Spec 0 §7-A / §8), runs INSIDE the guest.
#
# Verifies the Session-A image foundation and captures the sim tones for the
# host-side FFT verdict (bidirectional, Spec 0 §8):
#   1. system PipeWire + WirePlumber services are active, exactly one daemon of
#      each runs and the distro pipewire/wireplumber units are absent,
#   2. the GStreamer bridge elements (opusenc/opusdec/pipewiresrc/pipewiresink)
#      and the SSTV TX player elements (rawaudioparse/volume) are present,
#   2b. the SSTV decoder (python3 -m station_agent.sstv.rx_unit, numpy) starts,
#      binds its port and exits cleanly under the decoder unit's own sandbox,
#   3. WirePlumber named EXACTLY ONE RX node oe5xrx.slot1,
#   4. RX: record the 1 kHz tone off oe5xrx.slot1 (cable A tap),
#   5. TX: play a distinct 1500 Hz tone into oe5xrx.slot1.tx and capture it off
#      the reverse-cable dev0 tap — proves mic->TX works in sim for Session B.
# Both WAVs are shipped as base64; the host computes the RX(1 kHz)+TX(1500 Hz)
# Goertzel verdicts (goertzel.py) — no Python on the analysis path (2b only
# runs the agent's SSTV module). Runnable
# standalone on the CM4 bench too.
set -u

export PIPEWIRE_RUNTIME_DIR="${PIPEWIRE_RUNTIME_DIR:-/run/pipewire}"
# RX source node + the 8 kHz mono the sim now uses (Spec 0 §8/§12). Rate travels
# in the WAV header, so the host FFT is rate-agnostic.
NODE="${NODE:-oe5xrx.slot1}"
# Integer seconds only — passed to `timeout`, and BusyBox's timeout (minimal
# images) rejects fractional intervals ("invalid time interval"), which would
# make the RX capture fail immediately.
REC_SECS="${REC_SECS:-2}"
REC_RATE="${REC_RATE:-8000}"
REC_CHANNELS="${REC_CHANNELS:-1}"
WAV="${WAV:-/tmp/oe5xrx-rx.wav}"
# TX sink node + the raw dev0-capture tap (cable B) the TX tone lands on. A
# DISTINCT frequency (1500 Hz) so the TX Goertzel can't be fooled by RX bleed.
ALOOP_ID="${ALOOP_ID:-oe5xrxslot1}"
TX_NODE="${TX_NODE:-oe5xrx.slot1.tx}"
TX_TAP="${TX_TAP:-hw:${ALOOP_ID},0,0}"
TX_FREQ="${TX_FREQ:-1500}"
TX_SECS="${TX_SECS:-1}"
# The aloop playback substream that oe5xrx.slot1.tx (dev1 playback) drives; we
# wait for it to reach RUNNING before opening the capture tap, rather than a
# blind sleep that races pipewiresink link-up under TCG.
TX_PCM_STATUS="${TX_PCM_STATUS:-/proc/asound/${ALOOP_ID}/pcm1p/sub0/status}"
TXWAV="${TXWAV:-/tmp/oe5xrx-tx.wav}"
# Require at least ~0.4 s of captured s16 mono (rate*2*0.4 bytes); a truncated
# capture (slow pw-record link-up under TCG) must fail loud, not feed a
# confusing host-side FFT miss. 0.4 s @ 8 kHz mono s16 = 6400 bytes.
MIN_BYTES="${MIN_BYTES:-6400}"

fail() { echo "AUDIO-SELFTEST result=FAIL reason=$1"; exit 1; }

# Emit a WAV to the host as one B64:-tagged line between unique markers; the host
# keeps only B64: lines so a stray console line is dropped wholesale, not merged.
emit_wav() {  # $1=wav  $2=begin-marker  $3=end-marker
    echo "$2"
    printf 'B64:%s\n' "$(base64 -w0 "$1" 2>/dev/null || base64 "$1" | tr -d '\n')"
    echo "$3"
}

# 1) services -----------------------------------------------------------------
_i=0
while :; do
    a="$(systemctl is-active oe5xrx-pipewire 2>/dev/null || true)"
    b="$(systemctl is-active oe5xrx-wireplumber 2>/dev/null || true)"
    [ "$a" = active ] && [ "$b" = active ] && break
    _i=$((_i + 1)); [ "$_i" -ge 60 ] && fail "services_not_active(pipewire=$a wireplumber=$b)"
    sleep 1
done
echo "AUDIO-CHECK services=active pipewire=$a wireplumber=$b"

# 1b) exactly ONE daemon of each -----------------------------------------------
# The distro pipewire.service/.socket/pipewire-manager.socket bind the same
# /run/pipewire/pipewire-0 and raced ours for pipewire-0.lock at boot; the
# pipewire/wireplumber bbappends keep them (and the per-user units) out of the
# image. Gate on that here so a regression shows up on the booted image, not just
# in the recipe lint. Check the unit FILES in both system and user dirs (and both
# /lib and /usr/lib) — ours are oe5xrx-*, so these globs never match them.
distro=""
for _f in /lib/systemd/system/pipewire* /lib/systemd/system/wireplumber* \
          /lib/systemd/user/pipewire* /lib/systemd/user/wireplumber* \
          /usr/lib/systemd/system/pipewire* /usr/lib/systemd/system/wireplumber* \
          /usr/lib/systemd/user/pipewire* /usr/lib/systemd/user/wireplumber*; do
    [ -e "$_f" ] && distro="$distro ${_f}"
done
[ -z "$distro" ] || fail "distro_pipewire_units_present(${distro# })"
# One /proc pass counting both names, builtin read only (no fork per process —
# cheap under TCG). pipewire/wireplumber can be mid-restart (RestartSec), so poll
# until both counts are exactly 1 on two consecutive samples (~15 s budget).
count_daemons() {  # sets npw / nwp (no subshell)
    npw=0; nwp=0
    for _c in /proc/[0-9]*/comm; do
        read -r _comm 2>/dev/null < "$_c" || continue
        case "$_comm" in
            pipewire) npw=$((npw + 1)) ;;
            wireplumber) nwp=$((nwp + 1)) ;;
        esac
    done
}
_i=0; _ok=0
while :; do
    count_daemons
    if [ "$npw" -eq 1 ] && [ "$nwp" -eq 1 ]; then
        _ok=$((_ok + 1)); [ "$_ok" -ge 2 ] && break
    else
        _ok=0
    fi
    _i=$((_i + 1)); [ "$_i" -ge 15 ] && fail "daemon_count(pipewire=$npw wireplumber=$nwp)"
    sleep 1
done
echo "AUDIO-CHECK single-daemon=ok pipewire=$npw wireplumber=$nwp no-distro-units"

# 2) gstreamer bridge elements ------------------------------------------------
# The FULL live-bridge element set the agent's Opus bridge needs
# (station_agent/audio/opus_bridge.py). Beyond the Opus/PipeWire codecs this
# includes the RTP-over-UDP loopback elements (rtpopuspay/rtpopusdepay from
# plugins-good-rtp, udpsink/udpsrc from plugins-good-udp, rtpjitterbuffer from
# plugins-good-rtpmanager). Missing any of these = a silently dead live bridge
# (RC#1) even though the tone-shim substrate below still works — so gate on all.
# audioconvert/audioresample (pinned plugins-base split packages) are spawned by
# the bridge in both directions, so include them for the true full set.
# rawaudioparse + volume: the agent's SSTV TX player (station_agent/sstv_tx.py).
for el in opusenc opusdec pipewiresrc pipewiresink audioconvert audioresample \
          rtpopuspay rtpopusdepay udpsink udpsrc rtpjitterbuffer \
          rawaudioparse volume; do
    gst-inspect-1.0 "$el" >/dev/null 2>&1 || fail "no_$el"
done
echo "AUDIO-CHECK gst=ok opus,pipewire,rtp,udp,rtpmanager,convert,rawparse,volume elements present"

# 2b) SSTV decoder runtime -----------------------------------------------------
# oe5xrx-decoder@sstv-slotN runs `python3 -I -m station_agent.sstv.rx_unit` under
# the unit's sandbox. Run the same module with EVERY sandbox/identity/limit
# directive taken from the installed unit file itself (no copy that could drift):
# it imports numpy, binds 127.0.0.1:8299 (= slot 99, which no busboard has, so a
# live SSTV decoder on a bench is not disturbed) and exits 0 on stdin EOF. A missing
# python3-numpy or a W^X/memory/address-family clash fails here and not on the
# first SSTV start on a station. (The real instance is not started: it is
# BindsTo=station-agent and needs the agent's env file.)
DEC_UNIT=""
for f in /usr/lib/systemd/system/oe5xrx-decoder@.service \
         /lib/systemd/system/oe5xrx-decoder@.service; do
    [ -f "$f" ] && { DEC_UNIT="$f"; break; }
done
[ -n "$DEC_UNIT" ] || fail "no_decoder_unit"
set --
n=0
while IFS= read -r line; do
    case "$line" in
    # Keep in sync with test_decoder_static.py: it checks that every [Service]
    # key of the unit is either matched here or a known non-sandbox key.
    User=*|Group=*|SupplementaryGroups=*|Environment=*|NoNewPrivileges=*|\
    Protect*=*|Private*=*|Restrict*=*|LockPersonality=*|MemoryDenyWriteExecute=*|\
    SystemCallArchitectures=*|CapabilityBoundingSet=*|IPAddress*=*|MemoryMax=*|\
    CPUQuota=*|CPUWeight=*)
        set -- "$@" -p "$line"; n=$((n + 1)) ;;
    esac
done <<UNIT
$(sed -n '/^\[Service\]/,/^\[/p' "$DEC_UNIT")
UNIT
[ "$n" -ge 20 ] || fail "decoder_sandbox_parse_n=$n"
timeout 300 systemd-run -q --pipe --wait "$@" \
    python3 -I -m station_agent.sstv.rx_unit --port 8299 --rate 8000 </dev/null \
    || fail "sstv_rx_unit"
echo "AUDIO-CHECK sstv-decoder=ok rx_unit ran under the unit sandbox ($n directives)"
# The per-slot drop-ins (oe5xrx-decoder@sstv-slot<N>.service.d) must lift only
# SSTV instances to CPUQuota=100%; aprs keeps the template's 50%. `show` only
# loads the instances, nothing is started. LogLevelMax=info (6) keeps systemd's
# lifecycle lines and rx_unit's INFO/tracebacks in the journal.
q_sstv=$(systemctl show -P CPUQuotaPerSecUSec oe5xrx-decoder@sstv-slot1.service 2>/dev/null)
q_sstv99=$(systemctl show -P CPUQuotaPerSecUSec oe5xrx-decoder@sstv-slot99.service 2>/dev/null)
q_aprs=$(systemctl show -P CPUQuotaPerSecUSec oe5xrx-decoder@aprs-slot1.service 2>/dev/null)
if [ "$q_sstv" != 1s ] || [ "$q_sstv99" != 1s ] || [ "$q_aprs" != 500ms ]; then
    fail "decoder_cpuquota sstv=$q_sstv sstv99=$q_sstv99 aprs=$q_aprs"
fi
# CPUWeight=50 only ranks the decoder below the agent/PipeWire when it is
# their sibling in system.slice (not in a per-template slice).
for u in station-agent oe5xrx-pipewire oe5xrx-decoder@sstv-slot1; do
    sl=$(systemctl show -P Slice "$u.service" 2>/dev/null)
    [ "$sl" = system.slice ] || fail "slice_$u=$sl"
done
lvl=$(systemctl show -P LogLevelMax oe5xrx-decoder@sstv-slot1.service 2>/dev/null)
[ "$lvl" = 6 ] || fail "decoder_loglevelmax=$lvl"
echo "AUDIO-CHECK decoder-limits=ok CPUQuota sstv=$q_sstv aprs=$q_aprs LogLevelMax=$lvl"

# Dump audio-graph state so a failure is diagnosable from the CI console.
dump_audio_diag() {
    echo "--- diag: systemctl ---"
    systemctl --no-pager -l status oe5xrx-pipewire oe5xrx-wireplumber oe5xrx-sim-audio 2>&1 | sed 's/^/diag: /' | head -80
    echo "--- diag: wpctl status ---"
    timeout 8 wpctl status 2>&1 | sed 's/^/diag: /' | head -100
    echo "--- diag: pw-cli ls Node ---"
    timeout 8 pw-cli ls Node 2>&1 | sed 's/^/diag: /' | head -120
    echo "--- diag: /proc/asound/cards ---"
    sed 's/^/diag: /' /proc/asound/cards 2>&1
    echo "--- diag end ---"
}

# 3) exactly one slot node named by WirePlumber -------------------------------
# Detect the node by its node.name via `pw-cli ls Node` — NOT `wpctl status`,
# which lists audio nodes by DESCRIPTION ("OE5XRX slot1 audio RX (capture ...)"),
# never by node.name, so grepping wpctl for "oe5xrx.slot1" always misses even
# though the node exists. The exact `node.name = "<NODE>"` line (fixed-string
# match, incl. the closing quote) also excludes the TX sink "oe5xrx.slot1.tx" and
# any longer sibling like "oe5xrx.slot10".
node_line="node.name = \"${NODE}\""
_i=0
while :; do
    nodes="$(timeout 10 pw-cli ls Node 2>/dev/null || true)"
    count="$(printf '%s\n' "$nodes" | grep -cF "$node_line" || true)"
    [ "$count" -ge 1 ] && break
    _i=$((_i + 1))
    [ "$_i" -ge 40 ] && { dump_audio_diag; fail "node_${NODE}_absent"; }
    sleep 1
done
# A duplicate node.name means the recording target is ambiguous — fail loudly
# rather than record the wrong (silent) end.
if [ "$count" -gt 1 ]; then dump_audio_diag; fail "node_${NODE}_ambiguous(count=$count)"; fi
echo "AUDIO-CHECK node=$NODE present count=$count"

# Quiet the kernel console for the whole record+stream window so printk lines
# can't splice into the base64 blobs on the shared serial console. A trap restores
# the previous loglevel on EVERY exit path (normal, fail-via-exit, INT/TERM) — an
# interrupted run must never leave the console permanently quiet (matters for
# standalone/bench use) — and it keeps printk low until AFTER both the RX and TX
# base64 blobs have streamed.
prev_printk="$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null || true)"
restore_printk() {
    [ -n "$prev_printk" ] || return 0
    echo "$prev_printk" > /proc/sys/kernel/printk 2>/dev/null || true
}
trap restore_printk EXIT
trap 'restore_printk; exit 130' INT TERM
echo 1 > /proc/sys/kernel/printk 2>/dev/null || true

# 4) RX gate: record the 1 kHz tone off the slot RX node ----------------------
# pw-record has no duration flag; bound it with timeout. Capture stderr so a
# flag/format rejection is diagnosable instead of a silent empty recording.
rm -f "$WAV"
timeout "$REC_SECS" pw-record --target "$NODE" --channels "$REC_CHANNELS" --rate "$REC_RATE" --format s16 "$WAV" 2>/tmp/pw-record.err || true

if [ ! -s "$WAV" ]; then
    sed 's/^/pw-record: /' /tmp/pw-record.err 2>/dev/null
    fail "empty_rx_recording"
fi
bytes="$(wc -c < "$WAV")"
if [ "$bytes" -lt "$MIN_BYTES" ]; then
    sed 's/^/pw-record: /' /tmp/pw-record.err 2>/dev/null
    fail "short_rx_recording(bytes=$bytes min=$MIN_BYTES)"
fi
echo "AUDIO-CHECK rx recorded bytes=$bytes node=$NODE rate=$REC_RATE"
emit_wav "$WAV" "AUDIO-WAV-B64-BEGIN" "AUDIO-WAV-B64-END"

# 5) TX gate: play a DISTINCT 1500 Hz tone into the TX sink and capture it off
# the reverse-cable tap (dev0 capture) ----------------------------------------
# Start the tone into oe5xrx.slot1.tx (PipeWire resumes dev1 playback), give the
# aloop cable time to prime, then raw-capture dev0 capture. gst pipewiresink
# targets the sink node by name; the raw arecord owns dev0 capture (WirePlumber
# disabled that PipeWire node, so no contention).
rm -f "$TXWAV"
gst-launch-1.0 -q \
    audiotestsrc is-live=true wave=sine freq="$TX_FREQ" ! \
    audioconvert ! audioresample ! \
    "audio/x-raw,format=S16LE,rate=${REC_RATE},channels=${REC_CHANNELS}" ! \
    pipewiresink "target-object=${TX_NODE}" sync=false > /tmp/tx-tone.log 2>&1 &
tx_pid=$!
# Wait until PipeWire has actually RESUMED the aloop playback end (reverse cable
# live) before opening the capture tap — otherwise the two ends can negotiate
# mismatched params or the tap records silence. Bounded (~10 s); if it never
# runs we still record (the host FFT then fails loudly, not silently).
_i=0
while [ "$_i" -lt 100 ]; do
    grep -q "state: RUNNING" "$TX_PCM_STATUS" 2>/dev/null && break
    _i=$((_i + 1)); sleep 0.1
done
arecord -t wav -D "$TX_TAP" -f S16_LE -r "$REC_RATE" -c "$REC_CHANNELS" -d "$TX_SECS" "$TXWAV" 2>/tmp/arecord.err || true
kill "$tx_pid" 2>/dev/null || true
# printk is restored by the EXIT trap AFTER the TX blob streams below — do not
# restore here, or kernel logs could splice into the TX base64.

if [ ! -s "$TXWAV" ]; then
    sed 's/^/arecord: /' /tmp/arecord.err 2>/dev/null
    sed 's/^/tx-tone: /' /tmp/tx-tone.log 2>/dev/null
    fail "empty_tx_recording"
fi
txbytes="$(wc -c < "$TXWAV")"
if [ "$txbytes" -lt "$MIN_BYTES" ]; then
    sed 's/^/arecord: /' /tmp/arecord.err 2>/dev/null
    fail "short_tx_recording(bytes=$txbytes min=$MIN_BYTES)"
fi
echo "AUDIO-CHECK tx recorded bytes=$txbytes sink=$TX_NODE tap=$TX_TAP freq=$TX_FREQ"
emit_wav "$TXWAV" "AUDIO-TXWAV-B64-BEGIN" "AUDIO-TXWAV-B64-END"

# In-guest checks passed; the host computes the final RX(1 kHz)+TX(1500 Hz) FFT.
echo "AUDIO-SELFTEST result=PASS checks=services,gst,node,rx,tx"
