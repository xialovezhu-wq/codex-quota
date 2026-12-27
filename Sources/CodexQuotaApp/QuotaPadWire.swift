import Foundation
import CryptoKit
import Darwin

/// Same-user Mach messages. A dedicated key is generated once by the local
/// quota process. It is unrelated to iPad pairing, Codex credentials and SMC.
struct QuotaPacket: Codable,Sendable {
    let id:String
    let stamp:Double
    let action:String
    let payload:Data
    init(_ action:String,_ body:[String:Any]=[:],id:String=UUID().uuidString) throws {
        self.id=id;stamp=Date().timeIntervalSince1970;self.action=action
        payload=try JSONSerialization.data(withJSONObject:body,options:[.sortedKeys])
    }
    var fields:[String:Any]{(try? JSONSerialization.jsonObject(with:payload)) as? [String:Any] ?? [:]}
}

enum QuotaPadWire {
    enum Failure:Error{case notAvailable,badKey,untrusted,timeout,tooLarge}
    static let name="local.xiazhibin.quota.touch.v1.\(getuid())"
    static let limit=196_608
    static let authenticated=Data(name.utf8)
    static let folder=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexQuota/HandsideBridge")
    static func key(create:Bool=false) throws -> SymmetricKey {
        let manager=FileManager.default
        if create{try manager.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
        var dir=stat()
        guard lstat(folder.path,&dir)==0,dir.st_mode & S_IFMT == S_IFDIR,dir.st_uid==getuid(),
              dir.st_mode & 0o077 == 0 else{throw Failure.badKey}
        let file=folder.appendingPathComponent("command.key")
        if create{
            let fd=open(file.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            if fd>=0 {
                defer{Darwin.close(fd)}
                let fresh=SymmetricKey(size:.bits256)
                let count=fresh.withUnsafeBytes{Darwin.write(fd,$0.baseAddress,$0.count)}
                guard count==32 else{throw Failure.badKey}
            }else if errno != EEXIST{throw Failure.badKey}
        }
        let fd=open(file.path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else{throw Failure.notAvailable}
        defer{Darwin.close(fd)}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_mode & S_IFMT == S_IFREG,info.st_uid==getuid(),
              info.st_nlink==1,info.st_mode & 0o077 == 0,info.st_size==32 else{throw Failure.badKey}
        var raw=Data(count:32)
        guard raw.withUnsafeMutableBytes({Darwin.read(fd,$0.baseAddress,32)})==32 else{throw Failure.badKey}
        return SymmetricKey(data:raw)
    }
    static func seal(_ message:QuotaPacket,key:SymmetricKey)throws->Data{
        let raw=try JSONEncoder().encode(message)
        guard raw.count<=limit-32,let packet=try AES.GCM.seal(raw,using:key,authenticating:authenticated).combined else{throw Failure.tooLarge}
        return packet
    }
    static func decode(_ wire:Data,key:SymmetricKey)throws->QuotaPacket{
        guard (28...limit).contains(wire.count) else{throw Failure.tooLarge}
        let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:wire),using:key,authenticating:authenticated)
        let value=try JSONDecoder().decode(QuotaPacket.self,from:plain)
        guard UUID(uuidString:value.id) != nil,value.action.utf8.count<42,value.stamp.isFinite,
              abs(Date().timeIntervalSince1970-value.stamp)<6 else{throw Failure.untrusted}
        return value
    }
    static func request(_ action:String,_ fields:[String:Any]=[:])throws->[String:Any]{
        guard !Thread.isMainThread,let remote=CFMessagePortCreateRemote(nil,name as CFString) else{throw Failure.notAvailable}
        let secret=try key(),message=try QuotaPacket(action,fields)
        let body=try seal(message,key:secret)
        var response:Unmanaged<CFData>?
        let status=CFMessagePortSendRequest(remote,1,body as CFData,0.45,1.25,CFRunLoopMode.defaultMode.rawValue,&response)
        guard status==kCFMessagePortSuccess,let bytes=response?.takeRetainedValue() as Data? else{throw Failure.timeout}
        let reply=try decode(bytes,key:secret)
        guard reply.id==message.id,reply.action=="result" else{throw Failure.untrusted}
        return reply.fields
    }
}
