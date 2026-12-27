import Foundation

@main struct HealthTests {
    static func main() throws {
        func report(_ object: [String: Any]) throws -> HealthReport {
            let raw = try JSONSerialization.data(withJSONObject: object)
            return HealthReport(json: object, raw: raw)
        }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
        }
        let missing = try report([:])
        check(missing.passed == nil && missing.status == "SMART unavailable", "Missing health must remain unknown")
        check(missing.temperature == "Unavailable", "Never synthesize a temperature")
        check(missing.wear == "Unavailable", "Missing endurance must remain unavailable")
        let sct = try report(["ata_sct_status": ["temperature": ["current": 34, "lifetime_max": 68]]])
        check(sct.temperature == "34 °C", "SCT status must use the current temperature")
        let historyOnly = try report(["ata_sct_status": ["temperature": ["lifetime_max": 68, "power_cycle_min": 20]]])
        check(historyOnly.temperature == "Not reported", "Historical extrema are not a current reading")
        for bad: Any in [-128, true, "34", 34.5] {
            let invalid = try report(["temperature": ["current": bad], "ata_sct_status": ["temperature": ["current": bad]]])
            check(invalid.temperature == "Not reported", "Unknown or malformed temperature must remain unavailable")
        }
        let unknownSCT = try report(["ata_sct_status": ["format_version": 3, "temperature": ["under_limit_count": 0, "over_limit_count": 0]]])
        check(unknownSCT.temperature == "Not reported" && unknownSCT.temperatureUnavailableReason != nil, "A readable status with no temperature must explain the missing firmware reading")
        let vendorNormal = try report(["model_name": "PLEXTOR PX-256M6Pro", "firmware_version": "1.05", "plextor_temperature_status": ["valid": true, "raw_value": 0]])
        check(vendorNormal.temperature == "Normal", "PlexTool normal status must be displayed without inventing Celsius")
        let vendorHigh = try report(["model_name": "PLEXTOR PX-256M6Pro", "firmware_version": "1.05", "plextor_temperature_status": ["valid": true, "raw_value": 255]])
        check(vendorHigh.temperature == "High" && vendorHigh.hasWarning, "PlexTool high temperature must produce a warning")
        let vendorUnknown = try report(["model_name": "PLEXTOR PX-256M6Pro", "firmware_version": "1.05", "plextor_temperature_status": ["valid": true, "raw_value": 35]])
        check(vendorUnknown.temperature == "Unavailable", "A vendor thermal flag must never be presented as degrees")
        for bad: Any in [true, "0", -1, 0.5, 4_294_967_296] {
            let invalid = try report(["model_name": "PLEXTOR PX-256M6Pro", "firmware_version": "1.05", "plextor_temperature_status": ["valid": true, "raw_value": bad]])
            check(invalid.temperature == "Unavailable" && !invalid.hasWarning, "Malformed vendor thermal status must not become a reading")
        }
        let wrongModel = try report(["model_name": "OTHER", "firmware_version": "1.05", "plextor_temperature_status": ["valid": true, "raw_value": 0]])
        check(wrongModel.temperature == "Unavailable", "Vendor thermal interpretation must be scoped to the qualified drive")
        let standardTemperature = try report(["temperature": ["current": 32], "ata_sct_status": ["temperature": ["current": 34]]])
        check(standardTemperature.temperature == "32 °C", "Standard current temperature takes precedence")

        let plextor = try report(["model_name": "PLEXTOR PX-256M6Pro", "in_smartctl_database": false, "endurance_used": ["current_percent": 0]])
        check(plextor.wear == "Unavailable", "An unrecognized ATA model's generic score must not become remaining life")
        check(plextor.wearUnavailableReason != nil, "Unknown ATA endurance must have a visible explanation")
        func m6Pro(_ cycles: Any, model: String = "PLEXTOR PX-256M6Pro") throws -> HealthReport {
            try report(["model_name": model, "in_smartctl_database": false, "endurance_used": ["current_percent": 0],
                        "ata_smart_attributes": ["table": [["id": 173, "name": "Unknown_Attribute", "value": 100, "raw": ["value": cycles]]]]])
        }
        let m6 = try m6Pro(265)
        check(m6.wear == "91% left", "M6 Pro must use PlexTool's raw AD count and integer rounding")
        check(m6.wearExplanation?.contains("265 erase cycles") == true && m6.wearUnavailableReason == nil, "The vendor method must be explained beside the estimate")
        for model in ["PLEXTOR PX-128M6Pro", "PLEXTOR PX-512M6Pro", "PLEXTOR PX-1TM6Pro", "plextor px-256m6pro"] {
            let sample = try m6Pro(265, model: model)
            check(sample.wear == "91% left", "A supported M6 Pro model was not recognized")
        }
        let knownMissing = try report(["model_name": "PLEXTOR PX-256M6Pro", "in_smartctl_database": true, "endurance_used": ["current_percent": 0]])
        check(knownMissing.wear == "Unavailable", "M6 Pro must not fall back to a generic score when its erase count is absent")
        let duplicate = try report(["model_name": "PLEXTOR PX-256M6Pro", "ata_smart_attributes": ["table": [
            ["id": 173, "raw": ["value": 265]], ["id": 173, "raw": ["value": 10]]
        ]]])
        check(duplicate.wear == "Unavailable", "Conflicting M6 Pro counters must not become a life estimate")
        for (cycles, expected) in [(0,100),(1,99),(29,99),(30,99),(264,91),(265,91),(300,90),(2999,0),(3000,0),(3001,0)] {
            let sample = try m6Pro(cycles)
            check(sample.wear == "\(expected)% left", "M6 Pro cycle boundary decoded incorrectly: \(cycles)")
        }
        for bad: Any in [-1, 1.5, true, "265", 3_000_000_000] {
            let sample = try m6Pro(bad)
            check(sample.wear == "Unavailable", "Malformed Plextor erase count must not become a life estimate")
        }
        for model in ["PLEXTOR PX-256M6S", "OTHER PX-256M6Pro", "PLEXTOR PX-256M6Pro fake"] {
            let sample = try m6Pro(265, model: model)
            check(sample.wear == "Unavailable", "M6 Pro formula applied to an unrelated model")
        }
        let ataStatistics: [String: Any] = ["in_smartctl_database": false, "endurance_used": ["current_percent": 0], "ata_device_statistics": ["pages": [
            ["number": 7, "table": [["offset": 8, "value": 27, "flags": ["valid": true, "normalized": true]]]]
        ]]]
        let standardWear = try report(ataStatistics)
        check(standardWear.wear == "73% left" && standardWear.wearUnavailableReason == nil, "Valid standard endurance must override an unknown model's generic score")
        let invalidStatistics = try report(["in_smartctl_database": false, "endurance_used": ["current_percent": 0], "ata_device_statistics": ["pages": [
            ["number": 7, "table": [["offset": 8, "value": 27, "flags": ["valid": false, "normalized": true]]]]
        ]]])
        check(invalidStatistics.wear == "Unavailable", "Invalid standard endurance must not become a life estimate")
        let ataWear = try report(["in_smartctl_database": true, "endurance_used": ["current_percent": 24]])
        check(ataWear.wear == "76% left", "ATA endurance must be converted from used to remaining")
        let ataWorn = try report(["in_smartctl_database": true, "endurance_used": ["current_percent": 110]])
        check(ataWorn.wear == "0% left", "ATA endurance must not go below zero remaining")
        let invalidWear = try report(["in_smartctl_database": true, "endurance_used": ["current_percent": -1]])
        check(invalidWear.wear == "Unavailable", "Invalid endurance must not appear healthy")
        let nvme = try report(["smart_status": ["passed": true], "nvme_smart_health_information_log": [
            "temperature": 41, "percentage_used": 8, "media_errors": 0, "unsafe_shutdowns": 12, "power_on_hours": 6020
        ]])
        check(nvme.status == "SMART passed" && !nvme.hasWarning, "Unsafe shutdown count alone is not media failure")
        check(nvme.temperature == "41 °C", "Native NVMe temperature must remain readable")
        check(nvme.wear == "92% left" && nvme.powerHours == "6020 h", "Endurance must show estimated life remaining")
        check(!nvme.selfTestSupported, "NVMe optional commands are not proof of transport self-test support")
        let nvmeWorn = try report(["smart_status": ["passed": true], "nvme_smart_health_information_log": ["percentage_used": 112]])
        check(nvmeWorn.hasWarning && nvmeWorn.wear == "0% left", "Exhausted endurance must show zero remaining")
        let critical = try report(["smart_status": ["passed": false]])
        check(critical.status == "Action needed", "Overall device failure takes priority")
        let ata = try report(["smart_status": ["passed": true], "ata_smart_attributes": ["table": [
            ["id": 197, "name": "Current_Pending_Sector", "raw": ["value": 2, "string": "2"], "when_failed": ""],
            ["id": 199, "name": "UDMA_CRC_Error_Count", "raw": ["value": 100, "string": "100"], "when_failed": ""]
        ]], "ata_smart_data": ["capabilities": ["self_tests_supported": true], "self_test": ["status": ["value": 249, "string": "Test in progress"]]]])
        check(ata.status == "Review warnings" && ata.attributes[0].warning && !ata.attributes[1].warning, "Warn about pending media without declaring historical CRC counts media failure")
        check(ata.selfTestSupported && ata.testRunning, "ATA capabilities and in-progress nibble should be recognized")
        let failedAttribute = try report(["ata_smart_attributes": ["table": [
            ["id": 1, "name": "Read_Error", "raw": ["value": 0], "when_failed": "In_the_past"]
        ]]])
        check(failedAttribute.hasWarning, "Past normalized threshold failure must stay visible")
        for valid in ["disk0", "disk6", "disk123"] { check(Inventory.validDisk(valid), "Whole BSD disk rejected") }
        for bad in ["disk", "disk0s1", "/dev/disk0", "disk1;touch /tmp/x", "disk2\n", "../disk0", "disk-1"] {
            check(!Inventory.validDisk(bad), "Unsafe disk input accepted: \(bad)")
        }
        if CommandLine.arguments.count == 2 {
            let raw = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            let object = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
            let live = HealthReport(json: object, raw: raw)
            check(live.passed != nil && !live.attributes.isEmpty, "Native response did not decode")
            if live.model == "PLEXTOR PX-256M6Pro", object["in_smartctl_database"] as? Bool == false {
                let table = (object["ata_smart_attributes"] as? [String: Any])?["table"] as? [[String: Any]] ?? []
                if let raw = table.first(where: { $0["id"] as? Int == 173 })?["raw"] as? [String: Any], let cycles = raw["value"] as? Int {
                    check(live.wear == "\((3000 - min(3000, cycles)) / 30)% left", "Native M6 Pro erase count did not use PlexTool's method")
                }
                print("Plextor estimated life: \(live.wear)")
            }
        }
        print("Health parsing and input safety checks passed")
    }
}
