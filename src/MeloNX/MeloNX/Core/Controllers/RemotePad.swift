//
//  RemotePad.swift
//  MeloNX
//
//  skyrim-iphone: lets a PC drive the on-screen virtual controller through the USB cable.
//  The PC reaches this port via usbmuxd; it listens on loopback only, so nothing on Wi-Fi can connect.
//  Packet, 64 bytes little-endian: u8 version(1), u8 flags, u16 pad, u32 seq, u64 timestamp,
//  u64 buttons (bit = index in `buttons` below), f32 LX LY RX RY, 6 x f32 motion (ignored).
//

import Foundation
import Network
import Melo_Controller

final class RemotePad {
    static let shared = RemotePad()
    static let port: UInt16 = 42069
    static let packetSize = 64

    // Same order as VirtualControllerButton.rawValue, which is what the PC sends.
    private static let buttons: [VirtualControllerButton] = [
        .A, .B, .X, .Y, .back, .guide, .start, .leftStick, .rightStick,
        .leftShoulder, .rightShoulder, .dPadUp, .dPadDown, .dPadLeft, .dPadRight,
        .leftTrigger, .rightTrigger,
    ]

    private let queue = DispatchQueue(label: "com.skyrim-iphone.remotepad", qos: .userInteractive)
    private var listener: NWListener?
    private var lastButtons: UInt64 = 0

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            params.allowLocalEndpointReuse = true
            guard let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!) else { return }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state {   // e.g. port busy after backgrounding: retry shortly
                    self?.queue.asyncAfter(deadline: .now() + 2) { self?.listener = nil; self?.start() }
                }
            }
            listener = l
            l.start(queue: queue)
        }
    }

    private func accept(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.releaseAll()
            default: break
            }
        }
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: Self.packetSize, maximumLength: Self.packetSize) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, data.count == Self.packetSize, data.first == 1 {
                self.apply(Data(data))
            }
            if done || error != nil {
                c.cancel()
                self.releaseAll()   // never leave a button held when the PC disconnects
                return
            }
            self.receive(c)
        }
    }

    private func apply(_ d: Data) {
        let mask = d.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self)) }
        func axis(_ offset: Int) -> Double {
            Double(Float(bitPattern: d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }))
        }
        set(mask: mask, lx: axis(24), ly: axis(28), rx: axis(32), ry: axis(36))
    }

    private func releaseAll() {
        set(mask: 0, lx: 0, ly: 0, rx: 0, ry: 0)
    }

    private func set(mask: UInt64, lx: Double, ly: Double, rx: Double, ry: Double) {
        let changed = mask ^ lastButtons
        lastButtons = mask
        let pad = ControllerManager.shared.virtualController
        pad.inputQueue.async {
            for (bit, button) in Self.buttons.enumerated() where changed & (1 << UInt64(bit)) != 0 {
                pad.setButtonState(mask & (1 << UInt64(bit)) != 0 ? 1 : 0, for: button)
            }
            pad.thumbstickMoved(.left, x: lx, y: ly)
            pad.thumbstickMoved(.right, x: rx, y: ry)
        }
    }
}
