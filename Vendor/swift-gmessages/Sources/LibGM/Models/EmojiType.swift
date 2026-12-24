import GMProto

extension Conversations_EmojiType {
    /// The protocol has its own value for the standard reactions; everything else is `custom`.
    public init(emoji: String) {
        switch emoji {
        case "👍": self = .like
        case "😍": self = .love
        case "😂": self = .laugh
        case "😮": self = .surprised
        case "😥": self = .sad
        case "😠": self = .angry
        case "👎": self = .dislike
        case "🤔": self = .questioning
        case "😢": self = .cryingFace
        case "😡": self = .poutingFace
        case "❤", "❤️": self = .redHeart
        default: self = .custom
        }
    }
}
