import Foundation
import Testing
@testable import AtriumHAP

@Suite("HAP Bridge, Dynamic Database & Catalog")
struct HAPBridgeAndCatalogTests {
    @Test("Bridge database creates aid=1 with AccessoryInformation and HAPProtocolInformation")
    func bridgeDatabaseRootAccessory() async throws {
        let db = HAPAccessoryDatabase.makeBridgeDatabase(
            name: "Atrium Hub",
            serialNumber: "ATR-0001"
        )
        let accessories = await db.allAccessories()
        #expect(accessories.count == 1)
        #expect(accessories[0].aid == 1)
        #expect(accessories[0].services.map(\.type) == [HAPUUID.accessoryInformation, HAPUUID.hapProtocolInformation])
    }

    @Test("Dynamic upsert & remove of bridged accessories detects structural changes")
    func dynamicUpsertAndRemove() async throws {
        let db = HAPAccessoryDatabase.makeBridgeDatabase(name: "Atrium Hub", serialNumber: "ATR-0001")

        var iid = 1
        let info = HAPCatalog.makeAccessoryInformationService(
            startIID: &iid,
            name: "Desk Lamp",
            manufacturer: "Atrium",
            model: "Virtual Switch",
            serialNumber: "SW-1"
        )
        let switchService = HAPService(
            iid: 10,
            type: HAPUUID.switch,
            isPrimary: true,
            characteristics: [
                HAPCharacteristic(iid: 11, type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("Desk Lamp")),
                HAPCharacteristic(iid: 12, type: HAPUUID.on, perms: [.pairedRead, .pairedWrite, .events], format: .bool, value: .bool(false)),
            ]
        )
        let lamp = HAPAccessory(aid: 2, services: [info, switchService])

        let inserted = await db.upsertAccessory(lamp)
        #expect(inserted == true)
        #expect(await db.allAccessories().count == 2)

        // Updating with identical structure (only value changed) should not claim structural change
        var lampOn = lamp
        lampOn.services[1].characteristics[1].value = .bool(true)
        let sameStructure = await db.upsertAccessory(lampOn)
        #expect(sameStructure == false)

        // Removing accessory clears it from DB
        let removed = await db.removeAccessory(aid: 2)
        #expect(removed == true)
        #expect(await db.allAccessories().count == 1)
        #expect(await db.removeAccessory(aid: 2) == false)
    }

    @Test("Async read handler updates characteristic value on GET /characteristics")
    func pullReadHandlerInvoked() async throws {
        let db = HAPAccessoryDatabase.makeBridgeDatabase(name: "Atrium Hub", serialNumber: "ATR-0001")
        var iid = 1
        let info = HAPCatalog.makeAccessoryInformationService(
            startIID: &iid,
            name: "Patio Temp",
            manufacturer: "Atrium",
            model: "TempSensor",
            serialNumber: "TMP-1"
        )
        let tempService = HAPService(
            iid: 20,
            type: HAPUUID.temperatureSensor,
            isPrimary: true,
            characteristics: [
                HAPCharacteristic(
                    iid: 21,
                    type: HAPUUID.currentTemperature,
                    perms: [.pairedRead, .events],
                    format: .float,
                    value: .float(20.0),
                    minValue: -40,
                    maxValue: 100
                ),
            ]
        )
        await db.upsertAccessory(HAPAccessory(aid: 2, services: [info, tempService]))

        let tempCID = HAPCharacteristicID(aid: 2, iid: 21)
        await db.setReadHandler(for: tempCID) { _ in
            .float(23.5)
        }

        let resp = await db.handleGetCharacteristics(queryItems: ["id": "2.21"], subscribedIDs: [])
        #expect(resp.statusCode == 200)
        let json = try JSONSerialization.jsonObject(with: resp.body) as? [String: Any]
        let chars = json?["characteristics"] as? [[String: Any]]
        #expect((chars?.first?["value"] as? Double) == 23.5)
        #expect(await db.value(for: tempCID) == .float(23.5))
    }

    @Test("Configuration number increments and wraps cleanly at 65535 -> 1")
    func configurationNumberRollover() async throws {
        let store = InMemoryHAPPairingStore(state: HAPAccessoryState(configurationNumber: 65_534))
        let s1 = try await store.incrementConfigurationNumber()
        #expect(s1.configurationNumber == 65_535)
        let s2 = try await store.incrementConfigurationNumber()
        #expect(s2.configurationNumber == 1)

        let db = HAPAccessoryDatabase.makeBridgeDatabase(name: "Atrium Hub", serialNumber: "ATR-0001")
        let server = HAPServer(
            configuration: HAPServerConfiguration(
                displayName: "Atrium Hub",
                model: "Atrium Bridge",
                category: .bridge,
                advertiseBonjour: false
            ),
            database: db,
            pairingStore: store
        )
        let next = try await server.bumpConfigurationNumberAndRefreshBonjour()
        #expect(next == 2)
    }
}
