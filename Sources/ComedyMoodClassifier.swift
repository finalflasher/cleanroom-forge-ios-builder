import Foundation

struct MoodDetectionResult {
    let mood: ComedyMood
    let score: Double
    let matchedCue: String
}

final class ComedyMoodClassifier {
    private let builtInLexicon: [ComedyMood: [(String, Double)]] = [
        .shock: [
            ("kya", 1.3), ("क्या", 1.3), ("sach mein", 1.8), ("सच में", 1.8),
            ("are baap re", 2.0), ("बाप रे", 2.0), ("hey maa", 2.2), ("हे माँ", 2.2),
            ("mataji", 2.2), ("माताजी", 2.2), ("pakda gaya", 2.0), ("पकड़ा गया", 2.0),
            ("khatam", 1.4), ("खत्म", 1.4), ("seriously", 1.5), ("no way", 1.8),
            ("bhai kya", 1.5), ("भाई क्या", 1.5), ("jhooth", 1.5), ("झूठ", 1.5),
            ("dhokha", 1.8), ("धोखा", 1.8), ("impossible", 1.5), ("unbelievable", 1.6),
            ("wtf", 2.0), ("omg", 1.8), ("hain", 1.2), ("हैं", 1.2), ("shock", 1.6),
            ("pagal ho gaya", 1.8), ("पागल हो गया", 1.8), ("busted", 1.8), ("plot twist", 2.0)
        ],
        .funny: [
            ("haha", 2.0), ("lol", 1.8), ("mazaak", 1.7), ("मज़ाक", 1.7), ("मजाक", 1.7),
            ("comedy", 1.8), ("कॉमेडी", 1.8), ("pagal", 1.3), ("पागल", 1.3),
            ("bewakoof", 1.6), ("बेवकूफ", 1.6), ("gajab", 1.6), ("गजब", 1.6),
            ("jugaad", 1.8), ("जुगाड़", 1.8), ("bawaal", 1.6), ("बवाल", 1.6),
            ("hasna", 1.5), ("हंसी", 1.5), ("joke", 1.7), ("जोक", 1.7),
            ("funny", 1.7), ("ulta", 1.3), ("उल्टा", 1.3), ("chalaak", 1.4),
            ("चालाक", 1.4), ("bakchodi", 1.8), ("mast", 1.1), ("मस्त", 1.1),
            ("sahi hai", 1.3), ("सही है", 1.3), ("kya baat", 1.4), ("क्या बात", 1.4),
            ("bhai sahab", 1.4), ("भाई साहब", 1.4), ("aaye haaye", 1.7), ("आए हाए", 1.7)
        ],
        .roast: [
            ("aukaat", 2.0), ("औकात", 2.0), ("shakal", 1.8), ("शक्ल", 1.8),
            ("rehne de", 1.6), ("रहने दे", 1.6), ("tere bas ka", 1.9), ("तेरे बस का", 1.9),
            ("chup", 1.4), ("चुप", 1.4), ("bakwaas", 1.7), ("बकवास", 1.7),
            ("feku", 1.9), ("फेंकू", 1.9), ("overacting", 2.0), ("ओवरएक्टिंग", 2.0),
            ("nautanki", 1.9), ("नौटंकी", 1.9), ("beizzati", 2.0), ("बेइज्जती", 2.0),
            ("savage", 1.8), ("burn", 1.5), ("roasted", 1.9), ("kuch bhi", 1.5),
            ("कुछ भी", 1.5), ("jhootha", 1.6), ("झूठा", 1.6), ("chal nikal", 1.8),
            ("चल निकल", 1.8), ("dimaag", 1.3), ("दिमाग", 1.3), ("nonsense", 1.6)
        ],
        .fail: [
            ("popat", 2.2), ("पोपट", 2.2), ("kat gaya", 2.0), ("कट गया", 2.0),
            ("barbaad", 1.9), ("बर्बाद", 1.9), ("paise gaye", 1.9), ("पैसे गए", 1.9),
            ("loss", 1.5), ("fail", 1.6), ("फेल", 1.6), ("galat", 1.3), ("गलत", 1.3),
            ("bhool gaya", 1.5), ("भूल गया", 1.5), ("toot gaya", 1.6), ("टूट गया", 1.6),
            ("cancelled", 1.6), ("कैंसिल", 1.6), ("kismat", 1.5), ("किस्मत", 1.5),
            ("dukh", 1.5), ("दुख", 1.5), ("gaya kaam se", 1.9), ("गया काम से", 1.9),
            ("late ho gaya", 1.5), ("लेट हो गया", 1.5), ("sorry", 1.1), ("rip", 1.7)
        ],
        .flirt: [
            ("babita", 2.4), ("बबीता", 2.4), ("sundar", 1.6), ("सुंदर", 1.6),
            ("cute", 1.6), ("क्यूट", 1.6), ("crush", 1.8), ("क्रश", 1.8),
            ("pyaar", 1.6), ("प्यार", 1.6), ("love", 1.4), ("date", 1.5), ("डेट", 1.5),
            ("handsome", 1.6), ("beautiful", 1.6), ("blush", 1.8), ("dil", 1.3), ("दिल", 1.3),
            ("shaadi", 1.6), ("शादी", 1.6), ("girlfriend", 1.7), ("boyfriend", 1.7),
            ("biwi", 1.6), ("बीवी", 1.6), ("romantic", 1.8), ("रोमांटिक", 1.8),
            ("setting", 1.5), ("सेटिंग", 1.5), ("good morning", 1.3)
        ],
        .awkward: [
            ("awkward", 2.0), ("silence", 1.8), ("सन्नाटा", 2.0), ("sannata", 2.0),
            ("boring", 1.6), ("बोरिंग", 1.6), ("koi nahi hasa", 2.2), ("कोई नहीं हंसा", 2.2),
            ("achha theek hai", 1.5), ("अच्छा ठीक है", 1.5), ("leave it", 1.4),
            ("chhod bhai", 1.4), ("छोड़ भाई", 1.4), ("pata nahi", 1.2), ("पता नहीं", 1.2)
        ],
        .drama: [
            ("kasam", 1.7), ("कसम", 1.7), ("rishta", 1.6), ("रिश्ता", 1.6),
            ("dushman", 1.8), ("दुश्मन", 1.8), ("badla", 1.8), ("बदला", 1.8),
            ("saazish", 2.0), ("साजिश", 2.0), ("raaz", 1.8), ("राज़", 1.8),
            ("breaking", 1.6), ("tension", 1.4), ("टेंशन", 1.4), ("police", 1.6),
            ("पुलिस", 1.6), ("boss", 1.3), ("बॉस", 1.3), ("problem", 1.3),
            ("प्रॉब्लम", 1.3), ("khatra", 1.7), ("खतरा", 1.7), ("dhamki", 1.9), ("धमकी", 1.9)
        ],
        .victory: [
            ("jeet", 1.6), ("जीत", 1.6), ("party", 1.6), ("पार्टी", 1.6),
            ("treat", 1.5), ("ट्रीट", 1.5), ("salary", 1.6), ("सैलरी", 1.6),
            ("bonus", 1.8), ("बोनस", 1.8), ("king", 1.5), ("legend", 1.7),
            ("winner", 1.7), ("sorted", 1.5), ("paisa", 1.5), ("पैसा", 1.5),
            ("celebration", 1.7), ("congratulations", 1.8), ("बधाई", 1.8), ("badhai", 1.8),
            ("top", 1.2), ("champion", 1.8), ("chha gaya", 2.0), ("छा गया", 2.0)
        ]
    ]

    func classify(
        recentText: String,
        customKeywords: [String: [String]],
        sensitivity: SensitivityMode,
        hadLoudBurst: Bool
    ) -> MoodDetectionResult? {
        let cleaned = recentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }

        // Focus primarily on the last ~10 words so stale earlier words don't re-trigger.
        let words = cleaned.split(whereSeparator: { $0.isWhitespace })
        let windowText = words.suffix(12).joined(separator: " ")

        var bestMood: ComedyMood?
        var bestScore: Double = 0
        var bestCue: String = ""

        for mood in ComedyMood.allCases {
            var score = 0.0
            var topCue = ""

            if let pairs = builtInLexicon[mood] {
                for (phrase, weight) in pairs {
                    if windowText.contains(phrase) {
                        score += weight
                        if topCue.isEmpty { topCue = phrase }
                    }
                }
            }

            if let extras = customKeywords[mood.rawValue] {
                for raw in extras {
                    let kw = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !kw.isEmpty && windowText.contains(kw) {
                        score += 2.4
                        topCue = kw
                    }
                }
            }

            // Boost shock/funny if speaker suddenly raised voice or laughed loudly.
            if hadLoudBurst && (mood == .funny || mood == .shock || mood == .roast) {
                score += 0.55
            }

            if score > bestScore {
                bestScore = score
                bestMood = mood
                bestCue = topCue
            }
        }

        if let mood = bestMood, bestScore >= sensitivity.minScoreThreshold {
            return MoodDetectionResult(mood: mood, score: bestScore, matchedCue: bestCue)
        }

        // Pure acoustic burst fallback (big group laugh or shout with no keyword match)
        if hadLoudBurst && sensitivity != .chill {
            return MoodDetectionResult(mood: .funny, score: 1.5, matchedCue: "Laugh / Energy Peak")
        }

        return nil
    }
}
