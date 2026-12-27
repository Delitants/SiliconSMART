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
        let plextor = try report(["model_name": "PLEXTOR PX-256M6Pro", "in_smartctl_database": false, "endurance_used": ["current_percent": 0]])
        check(plextor.wear == "Unavailable", "An unrecognized ATA model's generic score must not become remaining life")
        check(plextor.wearUnavailableReason != nil, "Unknown ATA endurance must have a visible explanation")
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
                check(live.wear == "Unavailable", "The native Plextor generic counter must not be presented as remaining life")
                print("Plextor estimated life: \(live.wear)")
            }
        }
        print("Health parsing and input safety checks passed")
    }
}
