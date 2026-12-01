SUMMARY = "OE5XRX passive-service decoder host (sandboxed systemd template + wrapper)"
DESCRIPTION = "Template unit oe5xrx-decoder@<decoder>-slot<N>.service, started and stopped \
by the station agent (never enabled at boot). The agent writes \
/run/oe5xrx/decoder/<instance>.env; the wrapper validates it and runs \
pw-record | direwolf (APRS: RX-only, KISS on 127.0.0.1) or \
pw-record | python3 -m station_agent.sstv.rx_unit (SSTV: NDJSON on 127.0.0.1). \
Runs as the unprivileged user 'oe5xrx-decoder' in group 'pipewire'."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = " \
    file://oe5xrx-decoder@.service \
    file://oe5xrx-decoder-run \
    file://50-oe5xrx-sstv-cpu.conf \
"

S = "${UNPACKDIR}"

# allarch: unit + shell script only (same reasoning as oe5xrx-audio-system).
inherit systemd useradd allarch

# Group 'pipewire' is created by the pipewire recipe; USERADD_DEPENDS orders the
# useradd so '--groups pipewire' resolves in the final /etc/group.
USERADD_PACKAGES = "${PN}"
USERADD_DEPENDS = "pipewire"
USERADD_PARAM:${PN} = "--system --no-create-home --home-dir /nonexistent --shell /sbin/nologin --user-group --groups pipewire oe5xrx-decoder"

# 'pipewire' (not only pipewire-tools) creates the group 'pipewire' in its preinst;
# the rootfs install must configure it BEFORE our useradd '--groups pipewire'
# (USERADD_DEPENDS only orders the build, not the package install).
# sstv: the decoder module ships in station-agent (station_agent.sstv.rx_unit)
# and is the only part of the agent that needs numpy (the agent itself does not).
RDEPENDS:${PN} = "bash direwolf pipewire pipewire-tools python3-numpy station-agent"

# Template unit: instances are started by the agent, never enabled at boot.
SYSTEMD_SERVICE:${PN} = "oe5xrx-decoder@.service"
SYSTEMD_AUTO_ENABLE = "disable"

do_install() {
    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${UNPACKDIR}/oe5xrx-decoder@.service ${D}${systemd_system_unitdir}/oe5xrx-decoder@.service

    # More CPU for SSTV instances only (CPUQuota=100%, aprs stays at the template's
    # 50%). One drop-in per possible SSTV slot: the wrapper accepts slot N only
    # with port 8200 + N <= 8299, so N = 0..99.
    # Tens digit "" or 1-9 times ones digit 0-9 = 0..99 without leading zeros
    # (BitBake's shell parser has no $((...)) arithmetic).
    for tens in "" 1 2 3 4 5 6 7 8 9; do
        for ones in 0 1 2 3 4 5 6 7 8 9; do
            slot="$tens$ones"
            install -d ${D}${systemd_system_unitdir}/oe5xrx-decoder@sstv-slot$slot.service.d
            install -m 0644 ${UNPACKDIR}/50-oe5xrx-sstv-cpu.conf \
                ${D}${systemd_system_unitdir}/oe5xrx-decoder@sstv-slot$slot.service.d/50-oe5xrx-sstv-cpu.conf
        done
    done

    install -d ${D}${libexecdir}/oe5xrx
    install -m 0755 ${UNPACKDIR}/oe5xrx-decoder-run ${D}${libexecdir}/oe5xrx/oe5xrx-decoder-run
}

FILES:${PN} = " \
    ${systemd_system_unitdir}/oe5xrx-decoder@.service \
    ${systemd_system_unitdir}/oe5xrx-decoder@sstv-slot*.service.d \
    ${libexecdir}/oe5xrx/oe5xrx-decoder-run \
"
