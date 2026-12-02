import Foundation
import Testing
@testable import MultiSessionAIManager

/// A host with two graphics cards showed one. The host service now lists every
/// card, and the GPU detail lists them under the machine's own figure.
@Suite struct GPUCardsTests {

    private let twoCards = #"""
    {"usagePercent":50.0,"modelName":"2 × NVIDIA GeForce RTX 5060 Ti","cores":0,"temperature":71.0,
     "memoryUsed":13312.0,"memoryTotal":32622.0,"utilizationAvailable":true,"powerWatts":158.75,
     "devices":[
      {"index":0,"modelName":"NVIDIA GeForce RTX 5060 Ti","usagePercent":10,"utilizationAvailable":true,
       "temperature":38,"memoryUsed":1024,"memoryTotal":16311,"powerWatts":7.5},
      {"index":1,"modelName":"NVIDIA GeForce RTX 5060 Ti","usagePercent":90.0,"utilizationAvailable":true,
       "temperature":71.0,"memoryUsed":12288.0,"memoryTotal":16311.0,"powerWatts":151.25}]}
    """#

    private let oneCard = #"""
    {"usagePercent":45.0,"modelName":"NVIDIA GeForce RTX 4090","cores":0,"temperature":62.0,
     "memoryUsed":8192.0,"memoryTotal":16384.0,"utilizationAvailable":true,"powerWatts":120.5,
     "devices":[
      {"index":0,"modelName":"NVIDIA GeForce RTX 4090","usagePercent":45.0,"utilizationAvailable":true,
       "temperature":62.0,"memoryUsed":8192.0,"memoryTotal":16384.0,"powerWatts":120.5}]}
    """#

    private func payload(gpu: String) throws -> HostMetricsModel.MetricsPayload {
        try JSONDecoder().decode(HostMetricsModel.MetricsPayload.self, from: Data(#"{"gpu":\#(gpu)}"#.utf8))
    }

    @Test @MainActor func everyCardOfTheHostReachesTheModel() throws {
        let model = HostMetricsModel()
        model.update(from: try payload(gpu: twoCards))

        #expect(model.gpu.cards.count == 2)
        #expect(model.gpu.cards[0] == GPUDevice(
            index: 0, modelName: "NVIDIA GeForce RTX 5060 Ti", usagePercent: 10, utilizationAvailable: true,
            temperature: 38, memoryUsed: 1024, memoryTotal: 16311, powerWatts: 7.5))
        #expect(model.gpu.cards[1].index == 1)
        #expect(model.gpu.cards[1].usagePercent == 90)
        #expect(model.gpu.cards[1].powerWatts == 151.25)
        // The bar keeps one figure for the machine: what the host made of all cards.
        #expect(model.gpu.usagePercent == 50)
        #expect(model.gpu.modelName == "2 × NVIDIA GeForce RTX 5060 Ti")
        #expect(model.gpuHistory == [50])
    }

    @Test @MainActor func aCardThatIsTakenOutLeavesTheList() throws {
        let model = HostMetricsModel()
        model.update(from: try payload(gpu: twoCards))
        model.update(from: try payload(gpu: oneCard))

        #expect(model.gpu.cards.isEmpty)
        #expect(model.gpu.devices?.count == 1)
        #expect(model.gpu.modelName == "NVIDIA GeForce RTX 4090")
    }

    @Test func aHostWithOneCardListsNone() throws {
        // Its figures are that card's own; a list of one would say them twice.
        let gpu = try #require(try payload(gpu: oneCard).gpu)
        #expect(gpu.devices?.count == 1)
        #expect(gpu.cards.isEmpty)

        let view = GPUMetricsDetailView(metrics: gpu)
        #expect(view.historyTitle == "RECENT LOAD")
        #expect(view.temperatureLabel == "GPU temperature")
        #expect(view.powerLabel == "GPU power")
        #expect(view.memoryUsedLabel == "VRAM used")
        #expect(view.memoryCapacityLabel == "VRAM capacity")
    }

    @Test func aHostServiceThatListsNoCardsIsReadAsBefore() throws {
        let gpu = try #require(try payload(gpu: #"""
        {"usagePercent":27.0,"modelName":"Apple M3","cores":10,"temperature":0.0,
         "memoryUsed":128.0,"memoryTotal":0.0}
        """#).gpu)
        #expect(gpu.devices == nil)
        #expect(gpu.cards.isEmpty)
        #expect(gpu.modelName == "Apple M3")
        #expect(gpu.hasUtilization)
    }

    @Test func aCardWithOddFiguresDoesNotCostTheReading() throws {
        // One card says almost nothing, one says it in the wrong types.
        let gpu = try #require(try payload(gpu: #"""
        {"usagePercent":12.0,"modelName":"A + B","cores":0,"temperature":40.0,
         "memoryUsed":0.0,"memoryTotal":0.0,"utilizationAvailable":true,"powerWatts":null,
         "devices":[
          {"modelName":"A","powerWatts":null},
          {"index":"second","modelName":"B","usagePercent":"busy","utilizationAvailable":true,"futureField":1}]}
        """#).gpu)
        #expect(gpu.usagePercent == 12)
        #expect(gpu.cards.count == 2)
        #expect(gpu.cards[0] == GPUDevice(modelName: "A"))
        #expect(gpu.cards[1] == GPUDevice(modelName: "B", utilizationAvailable: true))
    }

    @Test func aCardSaysOnlyWhatItKnows() {
        let busy = GPUDevice(index: 1, modelName: "NVIDIA GeForce RTX 5060 Ti", usagePercent: 90.4,
                             utilizationAvailable: true, temperature: 71, memoryUsed: 12288,
                             memoryTotal: 16311, powerWatts: 151.25)
        #expect(busy.formattedLoad == "90%")
        #expect(busy.formattedTemperature == "71°C")
        #expect(busy.formattedPower == "151W")
        #expect(busy.formattedMemory == "12.0 / 15.9 GiB")

        // A card Windows only knows by name: no figure is made up for it.
        let named = GPUDevice(index: 2, modelName: "AMD Radeon RX 580")
        #expect(named.formattedLoad == "—")
        #expect(named.formattedTemperature == "—")
        #expect(named.formattedPower == "—")
        #expect(named.formattedMemory == "—")

        // Shared memory: what is in use, without a size.
        #expect(GPUDevice(memoryUsed: 5132).formattedMemory == "5132 MiB")
    }

    @Test func theDetailSaysWhichFiguresAreOfAllCards() throws {
        let gpu = try #require(try payload(gpu: twoCards).gpu)
        let view = GPUMetricsDetailView(metrics: gpu)

        #expect(view.historyTitle == "AVERAGE LOAD")
        #expect(view.temperatureLabel == "Hottest card")
        #expect(view.powerLabel == "Total GPU power")
        #expect(view.memoryUsedLabel == "Total VRAM used")
        #expect(view.memoryCapacityLabel == "Total VRAM capacity")
    }
}
