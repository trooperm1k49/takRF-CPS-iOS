import SwiftUI
import WebKit
import ExternalAccessory
import UniformTypeIdentifiers

@main
struct TakRFCPSApp: App {
    var body: some Scene {
        WindowGroup { CPSHomeView() }
    }
}

struct CPSHomeView: View {
    var body: some View {
        CPSWebView()
            .ignoresSafeArea(edges: .bottom)
            .preferredColorScheme(.dark)
    }
}

struct CPSWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let content = WKUserContentController()
        content.add(context.coordinator, name: "takrf")
        content.addUserScript(WKUserScript(source: Self.serialShim, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let config = WKWebViewConfiguration()
        config.userContentController = content
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.055, green: 0.075, blue: 0.11, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        web.load(URLRequest(url: URL(string: "https://cps.takrf.com/codeplug/")!))
        context.coordinator.webView = web
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }

    // Adapts the Web Serial surface expected by the RadioFoundry editor to a native iOS message bridge.
    // Native radio I/O is available only for accessories exposing an authorized MFi External Accessory protocol.
    static let serialShim = #"""
    (() => {
      if (navigator.serial) return;
      const pending = new Map(); let seq = 1; const ports = new Map();
      const send = (method, ...args) => new Promise((resolve,reject) => {
        const id = seq++; pending.set(id,{resolve,reject});
        window.webkit.messageHandlers.takrf.postMessage({id,method,args});
      });
      const b64bytes = b64 => { const s=atob(b64), a=new Uint8Array(s.length); for(let i=0;i<s.length;i++)a[i]=s.charCodeAt(i); return a; };
      const bytes64 = v => { const a=v instanceof Uint8Array?v:new Uint8Array(v.buffer||v); let s=''; for(let i=0;i<a.length;i+=0x8000)s+=String.fromCharCode(...a.subarray(i,i+0x8000)); return btoa(s); };
      class Port extends EventTarget {
        constructor(info){ super(); this.info=info; this.key=info.key; this.readCtl=null; this.opened=false; this.readable=null; this.writable=null; }
        getInfo(){ return {usbVendorId:this.info.usbVendorId,usbProductId:this.info.usbProductId}; }
        async open(o={}) { if(this.opened) throw new DOMException('Already open','InvalidStateError'); await send('open',this.key,o.baudRate||9600,o.dataBits||8,o.stopBits||1,o.parity||'none'); this.opened=true;
          this.readable=new ReadableStream({start:c=>this.readCtl=c,cancel:()=>this.readCtl=null});
          this.writable=new WritableStream({write:v=>send('write',this.key,bytes64(v))}); }
        async close(){ if(this.readable?.locked||this.writable?.locked) throw new DOMException('A stream is locked','InvalidStateError'); await send('close',this.key); this.opened=false; this.readable=null; this.writable=null; }
        _data(b){ try{this.readCtl?.enqueue(b64bytes(b));}catch(e){} }
        _end(){try{this.readCtl?.close()}catch(e){} this.readCtl=null;this.opened=false;this.readable=null;this.writable=null;}
      }
      const portFor=i=>{let p=ports.get(i.key);if(!p)ports.set(i.key,p=new Port(i));return p;};
      class Serial extends EventTarget { async getPorts(){return (await send('getPorts')).map(portFor)} async requestPort(){return portFor(await send('requestPort'));} }
      Object.defineProperty(navigator,'serial',{value:new Serial(),configurable:true});
      window.__takrf={done:(id,ok,v)=>{const p=pending.get(id);if(!p)return;pending.delete(id);ok?p.resolve(v):p.reject(new DOMException(v?.message||'Accessory unavailable',v?.name||'NetworkError'));},data:(k,b)=>ports.get(k)?._data(b),lost:k=>ports.get(k)?._end()};
      const originalClick=HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click=function(){if(this.download&&this.href.startsWith('blob:')){const name=this.download,href=this.href;fetch(href).then(r=>r.blob()).then(async b=>window.webkit.messageHandlers.takrf.postMessage({method:'saveFile',args:[name,b.type||'application/octet-stream',bytes64(new Uint8Array(await b.arrayBuffer()))]}));return;}return originalClick.call(this);};
    })();
    """#
}

final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, StreamDelegate {
    weak var webView: WKWebView?
    private var sessions: [String: EASession] = [:]
    private var accessoryByKey: [String: EAAccessory] = [:]
    private var pendingOpen: [String: Int] = [:]
    // Set this to the protocol string supplied by the MFi accessory manufacturer.
    private let mfiProtocol = "com.takrf.serial"

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let method = body["method"] as? String else { return }
        let id = body["id"] as? Int
        let args = body["args"] as? [Any] ?? []
        if method == "saveFile", args.count >= 3, let name = args[0] as? String, let b64 = args[2] as? String,
           let data = Data(base64Encoded: b64) {
            save(data: data, name: name); return
        }
        guard let id else { return }
        switch method {
        case "getPorts":
            let ports = availableAccessories().map { accessoryInfo($0) }
            complete(id, ok: true, value: ports)
        case "requestPort":
            guard let accessory = availableAccessories().first else {
                complete(id, ok: false, value: ["message":"No compatible MFi serial accessory is connected. Generic USB-serial cables are not exposed to third-party iOS apps through Lightning.","name":"NotFoundError"]); return
            }
            complete(id, ok: true, value: accessoryInfo(accessory))
        case "open":
            guard args.count >= 2, let key = args[0] as? String, let baud = args[1] as? Int,
                  let accessory = accessoryByKey[key] else { complete(id, ok:false, value:["message":"Accessory not found","name":"NotFoundError"]); return }
            open(accessory: accessory, key: key, baud: baud, callID: id)
        case "write":
            guard args.count >= 2, let key = args[0] as? String, let b64 = args[1] as? String,
                  let data = Data(base64Encoded: b64), let output = sessions[key]?.outputStream else {
                complete(id, ok:false, value:["message":"Serial output stream is not open","name":"InvalidStateError"]); return
            }
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base, maxLength: data.count)
            }
            if written == data.count { complete(id, ok:true, value:NSNull()) }
            else { complete(id, ok:false, value:["message":"Accessory write failed","name":"NetworkError"]) }
        case "close":
            guard let key = args.first as? String else { complete(id,ok:true,value:NSNull()); return }
            if let session = sessions.removeValue(forKey: key) {
    session.inputStream?.close()
    session.outputStream?.close()
}
        default: complete(id,ok:false,value:["message":"Unsupported native bridge call: \(method)","name":"NotSupportedError"])
        }
    }

    private func availableAccessories() -> [EAAccessory] {
        let matches = EAAccessoryManager.shared().connectedAccessories.filter { $0.protocolStrings.contains(mfiProtocol) }
        for a in matches { accessoryByKey[String(a.connectionID)] = a }
        return matches
    }
    private func accessoryInfo(_ a: EAAccessory) -> [String: Any] {
        let key = String(a.connectionID); accessoryByKey[key] = a
        return ["key":key,"name":a.name,"usbVendorId":0,"usbProductId":0]
    }
    private func open(accessory: EAAccessory, key: String, baud: Int, callID: Int) {
        guard let session = EASession(accessory: accessory, forProtocol: mfiProtocol) else {
            complete(callID,ok:false,value:["message":"Could not create an MFi accessory session. Verify its protocol string and authorization.","name":"NotSupportedError"]); return
        }
        sessions[key] = session; pendingOpen[key] = callID
        session.inputStream?.delegate = self; session.outputStream?.delegate = self
        session.inputStream?.schedule(in: .main, forMode: .default); session.outputStream?.schedule(in: .main, forMode: .default)
        session.inputStream?.open(); session.outputStream?.open()
        // External Accessory protocols define their own framing/serial settings; baud is not set by EASession.
        _ = baud
    }
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard let (key, session) = sessions.first(where: { $0.value.inputStream === aStream || $0.value.outputStream === aStream }) else { return }
        if eventCode.contains(.openCompleted), let callID = pendingOpen.removeValue(forKey:key) { complete(callID,ok:true,value:NSNull()) }
        if eventCode.contains(.hasBytesAvailable), let input = session.inputStream {
            var buffer = [UInt8](repeating:0,count:4096); let n = input.read(&buffer,maxLength:buffer.count)
            if n > 0 { let b64 = Data(buffer.prefix(n)).base64EncodedString(); evaluate("window.__takrf?.data(\(js(key)),\(js(b64)))") }
        }
        if eventCode.contains(.errorOccurred) || eventCode.contains(.endEncountered) { evaluate("window.__takrf?.lost(\(js(key)))") }
    }
    private func complete(_ id: Int, ok: Bool, value: Any) {
        let valueJSON = json(value)
        evaluate("window.__takrf?.done(\(id),\(ok ? "true":"false"),\(valueJSON))")
    }
    private func evaluate(_ js: String) { DispatchQueue.main.async { self.webView?.evaluateJavaScript(js, completionHandler:nil) } }
    private func json(_ value: Any) -> String { guard let d = try? JSONSerialization.data(withJSONObject:value,options:[.fragmentsAllowed,.sortedKeys]), let s=String(data:d,encoding:.utf8) else{return "null"};return s }
    private func js(_ s: String) -> String { json(s) }
    private func save(data: Data, name: String) {
        let safe = URL(fileURLWithPath:name).lastPathComponent
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safe)
        do { try data.write(to:url,options:.atomic); DispatchQueue.main.async { self.presentShare(url) } }
        catch { print("takRF CPS save failed: \(error)") }
    }
    private func presentShare(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where:{$0.isKeyWindow})?.rootViewController else{return}
        let activity = UIActivityViewController(activityItems:[url],applicationActivities:nil)
        if let pop = activity.popoverPresentationController { pop.sourceView = root.view; pop.sourceRect = CGRect(x:root.view.bounds.midX,y:root.view.bounds.midY,width:0,height:0) }
        root.present(activity,animated:true)
    }
}
