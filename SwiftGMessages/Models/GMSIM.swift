import Foundation
import GMProto

/// One SIM in the paired phone, as reported in the phone's settings.
nonisolated struct GMSIM: Identifiable, Equatable, Hashable, Sendable {
    /// The phone's participant ID for this SIM. A conversation's `defaultOutgoingID` and an outgoing
    /// message's `participantID` both refer to it.
    let id: String
    /// 1-based position, for display.
    let slot: Int
    let payload: Settings_SIMPayload
    let carrierName: String
    let phoneNumber: String
    let colorHex: String

    var shortLabel: String { "SIM \(slot)" }

    var label: String {
        let details = [carrierName, phoneNumber].filter { !$0.isEmpty }
        return details.isEmpty ? shortLabel : "\(shortLabel) · \(details.joined(separator: " · "))"
    }

    /// The usable SIMs in a phone settings update, in slot order.
    static func sims(from settings: Settings_Settings?) -> [GMSIM] {
        guard let settings else { return [] }
        var seen: Set<String> = []
        return settings.simcards
            // The phone reports an empty slot as a SIM whose int1 is -1.
            .filter { $0.hasSimdata && $0.simdata.hasSimpayload && $0.simdata.int1 != -1 }
            .filter { !$0.simparticipant.id.isEmpty && seen.insert($0.simparticipant.id).inserted }
            .sorted { $0.simdata.simpayload.simnumber < $1.simdata.simpayload.simnumber }
            .enumerated()
            .map { index, card in
                let data = card.simdata
                return GMSIM(
                    id: card.simparticipant.id,
                    slot: index + 1,
                    payload: data.simpayload,
                    carrierName: data.carrierName.trimmingCharacters(in: .whitespacesAndNewlines),
                    phoneNumber: data.formattedPhoneNumber.isEmpty
                        ? data.internationalPhoneNumber
                        : data.formattedPhoneNumber,
                    colorHex: data.colorHex
                )
            }
    }
}

/// A SIM picked on this device for one conversation.
///
/// It only holds while the phone's own choice for the conversation stays what it was when the SIM
/// was picked, so switching SIM on the phone later wins.
nonisolated struct GMSIMChoice: Equatable, Sendable {
    let simID: String
    let phoneDefaultID: String

    func applies(whenPhoneDefaultIs currentID: String) -> Bool {
        phoneDefaultID.isEmpty || phoneDefaultID == currentID
    }
}
