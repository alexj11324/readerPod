// Narrow mirror of the exact canonical ContentBlock public members used by these tests.
public struct ContentBlock: Equatable {
    public let locatorID: String
    public let position: Int
    public let blockType: String
    public let plainText: String
    public init(locatorID: String, position: Int, blockType: String, plainText: String) {
        self.locatorID = locatorID; self.position = position; self.blockType = blockType; self.plainText = plainText
    }
}
