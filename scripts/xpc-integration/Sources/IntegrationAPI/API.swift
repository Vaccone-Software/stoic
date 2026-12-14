public import struct Foundation.Data
public import Stoic
public import StoicXPC

public enum Build {
    public static let id = "integration-1"
}

extension Backend {
    public static let integration = Backend.system("xpc.integration")
}

public enum IntegrationAPI {
    public static let pid = XPCMethod<XPCEmpty, Int32, Never>(Backend.integration.readOnly("pid"))
    public static let crash = XPCMethod<XPCEmpty, XPCEmpty, Never>(Backend.integration.notRepeatable("crash"))
    public static let block = XPCMethod<Int, XPCEmpty, Never>(Backend.integration.readOnly("block", length: .long))
    public static let wait = XPCMethod<XPCEmpty, Bool, Never>(Backend.integration.readOnly("wait", length: .long))
    public static let refuseToExit = XPCMethod<XPCEmpty, XPCEmpty, Never>(Backend.integration.idempotent("refuse_to_exit"))
    public static let blob = XPCMethod<Int, Data, Never>(Backend.integration.readOnly("blob"))
}
