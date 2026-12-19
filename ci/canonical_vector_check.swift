import Foundation

// CI harness（macOS job）：與 Sources/HotUpdate.swift 一起以釘版
// Xcode 的 swiftc 編譯後執行，驗證 Swift 端 canonicalData() 與
// hotupdate.py canonical_test_vectors() 的釘版向量逐位元組一致。
// HotUpdate.swift 只依賴 CryptoKit/Foundation，可單檔編譯；
// 若日後它開始依賴其他 Sources 檔案，本 harness 會在 CI 大聲
// 失敗，屆時須把新依賴一併加入 workflow 的 swiftc 參數，
// 不可拿掉本檢查讓 canonical 漂移默默上線。
@main
struct CanonicalVectorCheck {
    static func main() {
        if HotUpdater.canonicalVectorCheck() {
            print("Swift canonical vectors OK "
                + "(matches hotupdate.py canonical_test_vectors)")
        } else {
            FileHandle.standardError.write(Data(
                ("::error::Swift canonicalData() does not match "
                 + "hotupdate.py canonical vectors; signed packs "
                 + "would fail verification on device\n").utf8))
            exit(1)
        }
    }
}
