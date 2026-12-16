import Foundation
import SMCKit

// Small debugging CLI:
//   smctool list [prefix]      dump every key (optionally filtered by prefix) with type and value
//   smctool read KEY...        read individual keys
//   smctool fans               show fan info
//   smctool temps              show detected temperature sensors
//   smctool helper status|set FAN RPM|auto [FAN]   talk to the privileged helper

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    print("usage: smctool list [prefix] | read KEY... | fans | temps | helper ...")
    exit(1)
}

func makeSMC() -> SMC {
    do { return try SMC() } catch { fputs("\(error)\n", stderr); exit(1) }
}

switch cmd {
case "list":
    let smc = makeSMC()
    let prefix = args.count > 1 ? args[1] : ""
    for key in smc.allKeys() where key.hasPrefix(prefix) {
        if let v = try? smc.read(key) {
            let d = v.doubleValue.map { String(format: "%.3f", $0) } ?? "-"
            print("\(key)  [\(v.info.type)] size=\(v.info.size) attr=0x\(String(v.info.attributes, radix: 16))  \(d)  (\(v.hex))")
        } else if let info = smc.keyInfo(key) {
            print("\(key)  [\(info.type)] size=\(info.size)  <unreadable>")
        }
    }
case "read":
    let smc = makeSMC()
    for key in args.dropFirst() {
        do {
            let v = try smc.read(key)
            print("\(key) [\(v.info.type)] \(v.doubleValue.map { String($0) } ?? "-")  (\(v.hex))")
        } catch { print("\(key): \(error)") }
    }
case "fans":
    let smc = makeSMC()
    let fans = FanReader(smc: smc).readFans()
    if fans.isEmpty { print("no fans") }
    for f in fans {
        print("Fan \(f.index): actual=\(Int(f.actualRPM)) target=\(Int(f.targetRPM)) min=\(Int(f.minRPM)) max=\(Int(f.maxRPM)) mode=\(f.mode)")
    }
case "temps":
    let smc = makeSMC()
    let catalog = SensorCatalog(smc: smc)
    for s in catalog.sensors {
        let v = smc.readDouble(s.key) ?? .nan
        print(String(format: "%@  %-22@ %-6@ %6.1f °C", s.key, s.name, s.group.rawValue, v))
    }
case "helper":
    let client = HelperClient()
    let sub = args.count > 1 ? args[1] : "status"
    do {
        switch sub {
        case "status":
            let r = try client.send(HelperRequest(command: .status))
            print(r)
        case "set":
            guard args.count >= 4, let fan = Int(args[2]), let rpm = Double(args[3]) else { print("set FAN RPM"); exit(1) }
            print(try client.send(HelperRequest(command: .setTarget, fan: fan, rpm: rpm)))
            // keep the session alive briefly so the helper does not revert immediately
            for _ in 0..<10 { Thread.sleep(forTimeInterval: 1); _ = try? client.send(HelperRequest(command: .ping)) }
        case "auto":
            let fan = args.count > 2 ? Int(args[2]) : nil
            print(try client.send(HelperRequest(command: .setAuto, fan: fan)))
        default:
            print("unknown helper command")
        }
    } catch { print("helper error: \(error)") }
default:
    print("unknown command \(cmd)")
}
