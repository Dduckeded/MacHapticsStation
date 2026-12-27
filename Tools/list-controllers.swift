import Foundation

@main
struct ListControllers {
    static func main() {
        let detector = ControllerDetector()
        detector.onControllersChanged = { controllers in
            if controllers.isEmpty {
                print("(no controllers)")
            } else {
                for controller in controllers {
                    let vid = String(format: "%04X", controller.vendorID ?? 0)
                    let pid = String(format: "%04X", controller.productID ?? 0)
                    let serial = controller.serialNumber ?? ""
                    print("\(vid):\(pid)  \(controller.name)  (\(serial), \(controller.transport.rawValue))")
                }
            }
            fflush(stdout)
        }

        detector.start()
        RunLoop.main.run(until: Date().addingTimeInterval(6))
        detector.stop()
        exit(0)
    }
}
