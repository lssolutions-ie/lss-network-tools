# LinkXpert M3 — Firmware Teardown & Custom-Firmware Feasibility

Analysis of Softing LinkXpert M3 firmware `linkxpert_fw_v3.01.00` with a view to
replacing the stock GUI with our own application while keeping the vendor's
hardware layer.

**Status:** feasibility confirmed. Full GUI replacement is viable. The stock
hardware daemons can be retained as a hardware-abstraction layer.

---

## 1. Hardware / platform

| Item | Finding |
|------|---------|
| Main SoC | NXP i.MX7D (dual Cortex-A7) |
| Board | "T3 Wren / Revolver 2" (vendor: T3 LLC) |
| Test engine | Companion SoC-FPGA (Altera/Intel) — bitstream `socfpga.rbf`, `preloader-mkpimage.bin.{Cu,Si}` |
| Front-end MCU | PIC on `/dev/ttymxc5` — `flp_pic.hex`, `revolver_pic.hex` (power, battery, cable front-end) |
| Buses | `/dev/i2c-1` .. `/dev/i2c-4`, UART to PIC |
| OS | Buildroot 2020.08, Linux (ARM), SysV init |
| UI stack | Qt 5.12.4 on `linuxfb` (fb0, rotated 90°), virtual keyboard, tslib touch |

## 2. Boot & storage — A/B dual bank

- Dual-bank layout: rootfs on `mmcblk0p2` ↔ `p7`, kernel on `p1` ↔ `p6`,
  appfs on `p5`. Active bank selected by U-Boot env var `mmcroot`.
- **Automatic rollback:** if the application fails to start, the device reverts
  to the other bank ("switched back to an earlier version"). Permanent bricking
  is unlikely.
- i.MX HAB secure-boot strings are present in U-Boot, but this is standard. Fuse
  state can only be confirmed on first flash. Even if HAB were enforced it would
  gate bootloader/kernel only, **not** rootfs/appfs.

## 3. Update mechanism — **no code signing**

- Package: `linkxpert_fw_vX.Y.Z.tar.gz` on a USB stick.
- Verification is **SHA-512 integrity only** (`checksums.txt` bundled inside the
  package, checked with `/usr/bin/sha512sum`). Failure → "Bad File CRC. Upgrade
  Not Allowed."
- Because the checksum list ships inside the package, a modified image passes
  once checksums are regenerated. No signature/authenticity check observed.
- Apply path: unpack → `dd` `rootfs.ext2` / `appfs.ext2` onto the spare bank →
  `fw_setenv mmcroot ...` to flip banks → reboot.

## 4. Software architecture

The GUI does **not** drive hardware directly. Hardware is owned by separate
daemons; the GUI is a client.

```
  wren_gui  (Qt front-end)
     │  localhost TCP (127.0.0.1), IPCSocketThread / QAbstractSocket
     │  results returned as QByteArray messages
     ▼
  networktest_daemon   cabletest_daemon   discovery_daemon
  throughput           obtainip           debug_daemon
     │
     ▼
  /dev/i2c-*, /dev/ttymxc5 (PIC), SoC-FPGA (socfpga.rbf)
```

- Transport: localhost TCP. Result signals seen: `receivedPHYBERTTest`,
  `receivedPoETestResult`, `receivedPHYPortDiscoveryTest`, `receivedPHYDataTest`, …
- All binaries ship **unstripped with debug symbols**, daemons included.
- App logic sits behind one documented Qt class, `Revolver_API : QObject`, with
  controllers: `CableTestController`, `NetworkTestController`,
  `ThroughputController`, `SystemController`, `LinkManager`, `WifiOptionManager`,
  `PasswordManager`. A PC **demo mode** exists (hardware abstracted).

### Shared libraries (appfs `/usr/local/lib`)
`libCustomCrypto`, `liblicensemgr`, `libnet`, `libnetsnmp*`, `libpcap`, `libi2c`.

## 5. Stock feature set (reference for our menu)

206 API methods. Test actions:

- **Copper:** `runCableTest`, `runSingleCableTest` (wiremap), `runToneTest`,
  length (`runLengthConstantDiscovery`, `runNVPValueDiscovery`,
  `runZeroCalLengthTest`), `runSingleBERTest`, `runLinkBlinkTest`.
- **PoE:** `runPortPoEAnalysis`, `runPortAnalysis`.
- **Fiber:** `runFiberCableTest`, `runFiberLossFinder`, `runFiberSetReference`,
  `runFiberToolsTest`.
- **Network:** `runDHCPV4Test`, `startPingTest`, `startTracerouteTest`,
  `startVLANTest`, `startLLDPTest`, `startCDPTest`, `startNetworkDiscoveryTest`
  (+ passive), throughput.
- **Wi-Fi:** `requestWifiIPv4DHCP`, AP scan via `WifiOptionManager`.
- **System:** EEPROM, remote-unit pairing, battery/power, PDF reports.

## 6. Rewrite strategy

1. **Keep the vendor daemons as the HAL.** Replace only `wren_gui`. Our app
   speaks the same localhost-TCP IPC — no direct I2C/FPGA/PIC work required.
2. Reuse on-device Qt 5.12.4 and the `Revolver_API` skeleton.
3. Build incrementally: launch → connect to one daemon → one test end-to-end →
   add features using the list in §5.
4. Repackage with regenerated SHA-512 checksums, `dd` to the spare bank, keep
   stock firmware as the rollback bank.

### Open item
The **exact byte format of the GUI↔daemon IPC messages** is the remaining
unknown and the one hard dependency for driving real hardware from our code.
Both ends are unstripped, so it is extractable. This is the next task.

---

*Teardown performed on firmware image `linkxpert_fw_v3.01.00.tar.gz`
(`LinkeXpert-3.01.00`). Device is owned by LS Solutions; analysis is of our own
hardware for interoperability.*
