IFACE_TTL   = 0
IFACE_RS232 = 1
IFACE_RS422 = 2
IFACE_RS485 = 3
IFACE_SPI   = 4
IFACE_USB   = 5
IFACE_ETH   = 6
IFACE_CAN   = 7
IFACE_COUNT = 8

IFACE_NAMES = [
    "UART TTL",
    "UART RS-232",
    "UART RS-422",
    "UART RS-485",
    "SPI",
    "USB CDC",
    "Ethernet",
    "CAN",
]

IFACE_COLORS_DARK = [
    "#4FC3F7",   # TTL     — light blue
    "#81C784",   # RS-232  — light green
    "#FFD54F",   # RS-422  — amber
    "#FF8A65",   # RS-485  — orange
    "#CE93D8",   # SPI     — purple
    "#F48FB1",   # USB     — pink
    "#80DEEA",   # ETH     — cyan
    "#A1887F",   # CAN     — brown
]

IFACE_COLORS_LIGHT = [
    "#0277BD",   # TTL
    "#2E7D32",   # RS-232
    "#F57F17",   # RS-422
    "#BF360C",   # RS-485
    "#6A1B9A",   # SPI
    "#880E4F",   # USB
    "#006064",   # ETH
    "#5D4037",   # CAN
]

PROTO_SOF       = 0xAA
RESP_FLAG       = 0x80

CMD_GET_STATUS  = 0x01
CMD_SET_MASK    = 0x02
CMD_SET_BAUD    = 0x03
CMD_LOOPBACK    = 0x04
CMD_SAVE_CONFIG = 0x05
CMD_RESET       = 0x06
CMD_SET_SPI     = 0x07
CMD_SET_ETH     = 0x08
CMD_GET_CONFIG  = 0x09
CMD_SET_CAN     = 0x0A
CMD_INJECT      = 0x0B   # [iface][data...] → device routes it as if received on iface
CMD_SET_MONITOR = 0x0C   # [iface] link that receives route events (0xFF = off)
EVT_ROUTE       = 0x20   # device → host: [iface][dir 0=out/1=in][data...] for CAN/SPI

STANDARD_BAUDS = [
    300, 1200, 2400, 4800, 9600, 19200, 38400, 57600,
    115200, 230400, 460800, 921600, 1000000, 2000000, 3000000,
]

SOURCE_CTRL  = 100   # data from control COM port (not a device interface ID)
SOURCE_ETH   = 101   # data from GUI ETH TCP connection
SOURCE_USB   = 102   # data from GUI USB CDC monitor connection

# ── Version / build info ─────────────────────────────────────────────────────
# Update these constants before each release / build.
PROTOCOL_VERSION = "1.0"
GUI_VERSION      = "1.0"
GUI_BUILD_DATE   = "2026-11-19"

# Expected response payload layout for CMD_GET_STATUS (firmware → GUI):
#   [0]     FW version major
#   [1]     FW version minor
#   [2..5]  Uptime seconds (big-endian uint32)
#   [6]     Reset cause
#   [7]     Interface mask
#   [8..11] IPv4 address (little-endian on wire, copied from lwIP netif)
#   [12..15] Router drop counter (big-endian uint32)
#   [16..19] CAN controller state
#   [20..]  Firmware build date/time, ASCII "Mmm dd yyyy hh:mm:ss"
