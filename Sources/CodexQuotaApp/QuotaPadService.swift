import AppKit
import Foundation
import CryptoKit
import CodexQuotaCore
import CodexQuotaFans

/// Small, local interface for the user's iPad dashboard. Uses the original
/// quota, eye-break, keyboard and fan controllers. In particular it has no
/// direct sensor I/O, no helper registration and no privileged commands.
@MainActor
final class QuotaPadService {
    private let state:QuotaAppState
    private let instance=UUID().uuidString
    private var port:CFMessagePort?
    private var secret:SymmetricKey?
    private var seen:[String:Double]=[:]
    private var keyboardGuard:Task<Void,Never>?
    private var sessionCleaning=false
    private var lastVisit=0.0
    private var latestIntent=0.0
    private let now:()->Date
    private let eligible:@MainActor ()->Bool
    private let visible:@MainActor ()->Bool

    init(state:QuotaAppState,visible:@escaping @MainActor ()->Bool,now:@escaping ()->Date=Date.init,
         eligible:@escaping @MainActor ()->Bool=QuotaPadService.activePad){
        self.state=state;self.now=now;self.eligible=eligible;self.visible=visible
    }

    static func activePad()->Bool{ hostReady(controls:true) }
    static func hostReady(controls:Bool=false,eye:Bool=false)->Bool{
        let root=FileManager.default.homeDirectoryForCurrentUser
        let f=root.appendingPathComponent("Library/Application Support/Handside/运行状态.json")
        guard let data=try? Data(contentsOf:f),data.count<=12_288,
              let panel=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              (!controls || panel["view"] as? String=="10"),panel["visible"] as? Bool==true,
              (panel["directLease"] as? Bool==true || eye && panel["view"] as? String=="edge" && panel["eyeOverlay"] as? Bool==true),
              panel["portrait"] as? Bool==false,panel["screenHidden"] as? Bool==false,
              (panel["serviceLinked"] as? Bool==true || eye && panel["view"] as? String=="edge" && panel["eyeOverlay"] as? Bool==true),
              (!controls || panel["serviceReady"] as? Bool==true),
              let t=panel["stamp"] as? Double,(-1..<7).contains(Date().timeIntervalSince1970-t),
              let pid=panel["pid"] as? Int32,let app=NSRunningApplication(processIdentifier:pid),
              app.bundleIdentifier=="local.xiazhibin.handside",!app.isTerminated,
              app.bundleURL?.standardizedFileURL.path==root.appendingPathComponent("Applications/手边.app").path else{return false}
        return true
    }

    func start(){
        guard port==nil,let key=try? QuotaPadWire.key(create:true) else{return}
        var context=CFMessagePortContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),retain:nil,release:nil,copyDescription:nil)
        let callback:CFMessagePortCallBack={_,type,input,ctx in
            guard type==1,let ctx,let input,CFDataGetLength(input)<=QuotaPadWire.limit else{return nil}
            let owner=Unmanaged<QuotaPadService>.fromOpaque(ctx).takeUnretainedValue()
            let bytes=input as Data
            let reply=MainActor.assumeIsolated{try? owner.receive(bytes)}
            guard let reply else{return nil}
            return Unmanaged.passRetained(reply as CFData)
        }
        guard let channel=CFMessagePortCreateLocal(nil,QuotaPadWire.name as CFString,callback,&context,nil) else{return}
        secret=key;port=channel;CFMessagePortSetDispatchQueue(channel,.main)
    }
    func stop(){
        if sessionCleaning{state.keyboardCleaning.stop()}
        keyboardGuard?.cancel();keyboardGuard=nil;sessionCleaning=false
        if let port{CFMessagePortInvalidate(port)}
        port=nil;secret=nil;seen.removeAll()
    }

    private func receive(_ wire:Data)throws->Data{
        guard let secret else{throw QuotaPadWire.Failure.badKey}
        let msg=try QuotaPadWire.decode(wire,key:secret)
        let stamp=now().timeIntervalSince1970
        seen=seen.filter{$0.value>stamp}
        guard seen.count<160,seen[msg.id]==nil else{throw QuotaPadWire.Failure.untrusted}
        seen[msg.id]=msg.stamp+8
        let answer=dispatch(msg)
        return try QuotaPadWire.seal(QuotaPacket("result",answer,id:msg.id),key:secret)
    }

    private func watchKeyboard(){
        sessionCleaning=true
        keyboardGuard?.cancel()
        keyboardGuard=Task{[weak self] in
            let end=ProcessInfo.processInfo.systemUptime+120
            while !Task.isCancelled{
                do{try await Task.sleep(for:.milliseconds(450))}catch{return}
                guard let self else{return}
                if self.state.keyboardCleaning.status != .cleaning{self.sessionCleaning=false;return}
                if !self.eligible() || self.now().timeIntervalSince1970-self.lastVisit>5.5 ||
                    ProcessInfo.processInfo.systemUptime>=end{
                    self.state.keyboardCleaning.stop();self.sessionCleaning=false;return
                }
            }
        }
    }

    /// Finite operation set, expected state for each transition, no retry
    /// of a mutation on timeout. The next snapshot supplies actual results.
    func dispatch(_ msg:QuotaPacket)->[String:Any]{
        let fields=msg.fields
        let stamp=now().timeIntervalSince1970
        if msg.action=="snapshot"{
            if fields["visiting"] as? Bool==true && eligible(){lastVisit=stamp}
            return packet()
        }
        if msg.action=="eye.peek"{return eyePacket()}
        if msg.action=="eye.accept"{
            // The global iPad prompt may acknowledge its own pending interval.
            // It cannot reach any other service operation or start a new timer.
            guard fields.keys.count==2,fields["instance"] as? String==instance,
                  fields["ticket"] as? String==state.eyeRestTicket,
                  state.eyeRestPresentation.phase == .awaiting,
                  abs(stamp-msg.stamp)<4,msg.stamp>latestIntent,
                  Self.hostReady(eye:true) || eligible() else{return eyePacket(false)}
            latestIntent=msg.stamp
            state.startImmediateEyeRest()
            return eyePacket()
        }
        func reject(_ reason:String)->[String:Any]{
            var r=packet();r["ok"]=false;r["error"]=reason;return r
        }
        if msg.action=="moveWindowToPad"{
            // Only the requested display migration. It cannot change any
            // ongoing eye break, keyboard status, quota or thermal policy.
            guard fields["instance"] as? String==instance,abs(stamp-msg.stamp)<4,
                  Self.hostReady(),state.keyboardCleaning.status != .cleaning else{return reject("not_ready")}
            state.setPadOnly(true)
            return packet()
        }
        guard fields["instance"] as? String==instance,eligible(),abs(stamp-msg.stamp)<4,
              msg.stamp>latestIntent else{return reject("stale")}
        latestIntent=msg.stamp
        lastVisit=stamp
        let f=state.fans,fan=f.snapshot
        let eye=state.eyeRestPresentation.phase
        let arg=fields["value"] as? String ?? ""
        func integer()->Int?{
            guard let number=fields["number"] as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite,number.doubleValue>=0,number.doubleValue<=100000,
                  number.doubleValue==Double(number.intValue) else{return nil}
            return number.intValue
        }
        if msg.action.hasPrefix("fan."),msg.action != "fan.system"{
            guard fields["selection"] as? String==fan.selection.rawValue,
                  fields["mode"] as? String==fan.mode.rawValue,fan.canStartControl,
                  !fan.thermalProtectionActive else{return reject("control_unavailable")}
        }
        if msg.action.hasPrefix("eye."),fields["phase"] as? String != eye.rawValue{return reject("stale")}
        switch msg.action {
        case "refresh":state.refresh()
        case "sync":
            guard state.priceSyncReport?.checking==false else{return reject("checking")}
            state.syncPrices()
        case "eye.start" where eye == .idle:state.startEyeRest()
        case "eye.stop" where eye != .idle:state.endEyeRest()
        case "eye.resume" where eye == .paused:state.resumeEyeRest()
        case "eye.pause" where eye == .focusing || eye == .resting:state.pauseEyeRest()
        case "eye.now" where eye != .resting:state.startImmediateEyeRest()
        case "clean.start":
            guard state.keyboardCleaning.status != .cleaning,fields["confirmed"] as? Bool==true else{return reject("confirmation_required")}
            state.keyboardCleaning.toggle()
            if state.keyboardCleaning.status == .cleaning{watchKeyboard()}
        case "clean.stop":
            keyboardGuard?.cancel();sessionCleaning=false;state.keyboardCleaning.stop()
        case "fan.system":f.restoreSystem()
        case "fan.manual","fan.automatic":
            guard fields["confirmed"] as? Bool==true else{return reject("confirmation_required")}
            f.selectMode(msg.action=="fan.manual" ? .manual:.automatic)
        case "fan.strategy":
            guard fan.selection == .automatic,let strategy=FanAutomaticStrategy(rawValue:arg) else{return reject("stale")}
            f.setStrategy(strategy)
        case "fan.threshold":
            guard fan.selection == .automatic,let n=integer(),(40...90).contains(n) else{return reject("range")}
            f.setAutomaticThreshold(Double(n))
        case "fan.ceiling":
            guard fan.selection == .automatic,let n=integer(),let max=fan.commonMaximumRPM,n<=max else{return reject("range")}
            f.setAutomaticMaximum(n)
        case "fan.target":
            guard fan.selection == .manual,let n=integer(),let i=Int(arg),let sensor=fan.telemetry.fans.first(where:{$0.id==i}),
                  let max=sensor.writableMaximum,n<=max else{return reject("range")}
            f.setTarget(fan:i,rpm:n)
        default:return reject("invalid_action")
        }
        var answer=packet();answer["accepted"]=msg.action
        return answer
    }

    private func eyePacket(_ ok:Bool=true)->[String:Any]{
        let e=state.eyeRestPresentation
        return ["ok":ok,"instance":instance,"protocol":"quota-eye/1","time":now().timeIntervalSince1970,
                "phase":e.phase.rawValue,"remaining":e.remainingSeconds,"ticket":state.eyeRestTicket,
                "returnSeconds":state.eyeReturnSeconds]
    }
    func packet()->[String:Any]{
        let date=now()
        let eye=state.eyeRestPresentation
        let fan=state.fans.snapshot,thermal=fan.telemetry
        let hot=FanSafetyPolicy.temperatureWarning(for:thermal)
        var sensor:[String:Any]=["mode":fan.mode.rawValue,"modeLabel":fan.mode.label,"selection":fan.selection.rawValue,
            "helper":fan.helper.label,"enabled":fan.canStartControl && !fan.thermalProtectionActive,
            "protected":fan.thermalProtectionActive,"state":fan.controlUnavailableReason(at:date) ?? hot ?? fan.message ?? "",
            "strategy":fan.automatic.strategy.rawValue,"strategyLabel":fan.automatic.strategy.label,
            "threshold":fan.automatic.threshold,"sampled":thermal.sampledAt.timeIntervalSince1970,
            "fresh":thermal.temperatureSourcesFresh,"history":Array(state.fans.temperatureHistory.suffix(60))]
        if let cpu=thermal.cpuTemperature,cpu.isFinite{sensor["cpu"]=cpu}
        if let gpu=thermal.gpuTemperature,gpu.isFinite{sensor["gpu"]=gpu}
        sensor["limit"]=fan.commonMaximumRPM;sensor["ceiling"]=fan.automaticMaximumRPM
        sensor["fans"]=thermal.fans.prefix(8).map{f->[String:Any] in
            var data:[String:Any]=["id":f.id]
            data["rpm"]=f.actualRPM;data["target"]=fan.requestedTargets[f.id] ?? f.targetRPM
            data["max"]=f.writableMaximum
            return data
        }
        var rate:[String:Any]=[:]
        if let report=state.priceSyncReport{
            let help=report.help.replacingOccurrences(of:"Right-click for Official Prices.",with:"Try again in Handside under Prices.")
            rate=["label":report.label,"checking":report.checking,"summary":help,
                "caution":report.warning != nil || !report.failures.isEmpty || !report.missing.isEmpty || report.cacheFailed,
                "failureCount":report.failures.count,"missingCount":report.missing.count]
            rate["last"]=report.schedule.lastCompleteCheck?.timeIntervalSince1970
            rate["next"]=report.nextAttempt?.timeIntervalSince1970
            rate["checked"]=report.lastAttempt?.timeIntervalSince1970
        }
        let windows:[Any]=(state.quotaState == .signedOut ? []:(state.snapshot?.windows ?? []))
            .filter{!$0.isExpired(at:date)}
            .map{q ->[String:Any] in ["minutes":q.durationMinutes,"label":QuotaUI.duration(q.durationMinutes),"remaining":q.remainingPercent,
                                       "resetsAt":q.resetsAt.timeIntervalSince1970]}
        var data:[String:Any]=["ok":true,"protocol":"quota-pad/1","instance":instance,"time":date.timeIntervalSince1970,
            "version":Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "development",
            "quotaState":state.quotaState.rawValue,"windows":windows,"stale":state.isDataStale,
            "onMac":visible(),"preferPad":state.padOnly,"fan":sensor,"price":rate,
            "keyboard":["cleaning":state.keyboardCleaning.status == .cleaning,"title":state.keyboardCleaning.status.title,
                        "help":state.keyboardCleaning.status.help,"pad":sessionCleaning] as [String:Any],
            "eye":["phase":eye.phase.rawValue,"remaining":eye.remainingSeconds,"warning":eye.isWarning,"prompts":eye.promptCount] as [String:Any]]
        data["fetched"]=state.snapshot?.fetchedAt.timeIntervalSince1970
        data["window"]=state.displayWindow?.durationMinutes
        data["budget"]=state.dailyAPIBudget
        if let bill=state.displayedBilling,let usage=state.todayUsage{
            let fx=state.exchangeRate.usdToCNY
            func tally(_ value:TokenTally)->[String:Any]{
                let ranked=value.modelBreakdown.sorted { $0.value.totalTokens > $1.value.totalTokens }
                let models=ranked.prefix(20).map { k,v -> [String:Any] in
                    let label=k.range(of:"^(gpt-|codex-|o[1-9])[a-z0-9._-]{0,45}$",options:.regularExpression) != nil ? k:"Unknown model"
                    return ["name":label,"tokens":v.totalTokens,"requests":v.requests,"yuan":v.usd*fx,"unpriced":v.unpricedTokens]
                }
                let tiers:[(OpenAIServiceTier,String)]=[(.standard,"Standard"),(.fast,"Fast"),(.ultrafast,"Ultra Fast"),(.unknown,"Unknown tier")]
                let rows:[Any]=tiers.compactMap{tier,name -> [String:Any]? in
                    let item=value.tier(tier)
                    if item.requests==0{return nil}
                    return ["name":name,"requests":item.requests,"tokens":item.totalTokens,"yuan":item.usd*fx,
                            "unpriced":item.unpricedTokens,"assumed":item.assumedRequests]
                }
                return ["tokens":value.totalTokens,"cached":value.cacheReadTokens,"input":value.uncachedInputTokens,
                        "written":value.cacheWriteTokens,"output":value.outputTokens,"requests":value.requests,
                        "unpriced":value.unpricedTokens,"yuan":value.usd*fx,"assumed":value.assumedTierRequests,
                        "models":models,"tiers":rows]
            }
            data["day"]=["day":usage.day,"at":usage.scannedAt.timeIntervalSince1970,"checking":usage.health.inProgress,
                "partial":usage.health.status != .complete,"all":tally(bill.all),"subscription":tally(bill.subscription),
                "api":tally(bill.api),"unresolved":tally(bill.unresolved),"exchange":fx,"rateDay":String(state.exchangeRate.asOf.prefix(10))] as [String:Any]
        }
        return data
    }
}
