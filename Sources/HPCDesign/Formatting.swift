import Foundation
import HPCCore

// Numbers, sizes and storage wording, shared by the app and the desktop
// widget so both say the same thing the same way.

// MARK: - Value formatting

public func number(_ value: Int?) -> String {
    value.map(String.init) ?? missingValuePlaceholder
}

/// Grouped thousands ("13,888") for counts in running text.
public func groupedNumber(_ value: Int) -> String {
    value.formatted(.number.grouping(.automatic))
}

/// "1 node", "3 nodes", "1,600 cores". `plural` defaults to noun + "s".
public func pluralized(_ count: Int, _ noun: String, plural: String? = nil) -> String {
    "\(groupedNumber(count)) \(count == 1 ? noun : (plural ?? noun + "s"))"
}

public func percentText(_ value: Double?) -> String {
    guard let value else {
        return missingValuePlaceholder
    }
    return "\(Int(value.rounded()))%"
}

/// A storage size the collector reports in GiB (quota, lfs and df figures
/// all use powers of 1024), labelled in binary units: "44.5 GiB", "999
/// GiB", "1,024 GiB", "12.5 TiB", and from 1,024 TiB "4.2 PiB". Below 10 TiB a size stays in whole GiB
/// rather than rounding to "1.0 TB": a 1,024 GiB limit printed as "1.0 TB"
/// beside "999 GB used" and "24.9 GB free" read as 99.9 % full with 1 GB
/// left, against the 98 % shown, and the figures no longer added up.
public func formatGB(_ value: Double?) -> String {
    binarySizeText(value, tebibytesFrom: 10 * 1024)
}

/// Node memory (Slurm's MiB divided by 1024), in the same binary units but
/// coarser — "754 GiB", "1.5 TiB" — since it is never set against a used
/// figure, and nodes a few MiB apart should not print "1,510–1,511 GiB".
public func formatMemoryGB(_ value: Double?) -> String {
    binarySizeText(value, tebibytesFrom: 1024)
}

/// A size in bytes (a file, a folder total, a transfer) in the binary
/// units of every storage figure, so a file and the quota it counts
/// against read alike: "512 B", "1.0 KiB", "18.7 MiB", "312 MiB",
/// "3.2 GiB". One decimal below 100 of a unit, none from 100.
public func byteSizeText(_ bytes: Int64) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
    guard bytes >= 1024 else {
        return "\(groupedNumber(Int(max(bytes, 0)))) B"
    }
    var value = Double(bytes)
    var index = 0
    while index < units.count - 1, value >= 1024 {
        value /= 1024
        index += 1
    }
    guard value >= 99.95 else {
        return String(format: "%.1f %@", value, units[index])
    }
    let whole = Int(value.rounded())
    if whole >= 1024, index < units.count - 1 {
        return String(format: "%.1f %@", value / 1024, units[index + 1])
    }
    return "\(groupedNumber(whole)) \(units[index])"
}

private func binarySizeText(_ value: Double?, tebibytesFrom threshold: Double) -> String {
    guard let value, value.isFinite else {
        return missingValuePlaceholder
    }
    // From 1,024 TiB (as "%.1f" would round it) on, PiB: a scratch
    // filesystem's free space reads "4.2 PiB", never "4270.2 TiB".
    if abs(value) / 1024 >= 1023.95 {
        return String(format: "%.1f PiB", value / (1024 * 1024))
    }
    if abs(value) >= threshold {
        return String(format: "%.1f TiB", value / 1024)
    }
    if abs(value) >= 100 {
        return "\(groupedNumber(Int(value.rounded()))) GiB"
    }
    return String(format: "%.1f GiB", value)
}

// MARK: - Formatting

public enum OverviewFormat {
    /// "4 running · 8 pending", "· 2 held" when there are any.
    public static func jobsText(_ counts: JobQueueCounts) -> String {
        var parts = ["\(groupedNumber(counts.running)) running", "\(groupedNumber(counts.pending)) pending"]
        if counts.held > 0 {
            parts.append("\(groupedNumber(counts.held)) held")
        }
        return parts.joined(separator: " · ")
    }

    /// The fullest space: over quota first, then the highest pressure; the
    /// first space in the Storage tab's order on a tie. Spaces without
    /// figures never win over one with them.
    public static func fullest(_ storage: [StorageSummary]) -> StorageSummary? {
        var best: (item: StorageSummary, key: Double)?
        for item in storage {
            let key = item.overQuota == true ? Double.infinity : (item.pressurePercent ?? -1)
            if best == nil || key > best!.key {
                best = (item, key)
            }
        }
        return best?.item
    }

    /// "85%", "92% files", "over quota".
    public static func storageFigure(_ item: StorageSummary) -> String {
        if item.overQuota == true {
            return "over quota"
        }
        if item.fileCountDominates, let files = item.fileUsedPercent {
            return "\(percentText(files)) files"
        }
        return percentText(usedPercent(item))
    }

    /// "3,468 GiB of 4,096 GiB", or "shared by all clusters" for home.
    public static func storageDetail(_ item: StorageSummary) -> String {
        item.kind.isSharedAcrossClusters ? "shared by all clusters" : usageText(item)
    }

    public static func usedPercent(_ item: StorageSummary) -> Double? {
        if let percent = item.usedPercent {
            return percent
        }
        guard let used = item.usedGB, let limit = item.limitGB ?? item.quotaGB, limit > 0 else {
            return nil
        }
        return used / limit * 100
    }

    /// "12.3 GiB of 65.0 GiB", falling back gracefully when the limit or the
    /// usage is unknown.
    public static func usageText(_ item: StorageSummary) -> String {
        let limit = item.limitGB ?? item.quotaGB
        switch (item.usedGB, limit) {
        case let (used?, limit?):
            return "\(formatGB(used)) of \(formatGB(limit))"
        case let (used?, nil):
            return "\(formatGB(used)) used"
        default:
            return missingValuePlaceholder
        }
    }

    /// Which mechanism governs the space. Older caches carry no quota type.
    public static func quotaCaption(_ item: StorageSummary) -> String? {
        if item.source == "unavailable" {
            // The collector tags unreadable rows quota_type "df"; captioning
            // them "Filesystem usage" would claim figures that do not exist.
            return item.unavailableCaption
        }
        switch item.quotaType?.lowercased() {
        case "nfs":
            return "NFS quota"
        case "lustre-project":
            return "Lustre project quota"
        case "lustre-user":
            return "Lustre user quota"
        case "df":
            return "Filesystem usage, no quota"
        default:
            return nil
        }
    }
}
