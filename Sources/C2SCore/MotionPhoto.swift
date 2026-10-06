import Foundation

/// F25 单文件 Motion Photo(Google Motion Photo format v1,兼容旧 MicroVideo 标签):
/// JPEG 主图 + 末尾直接拼接的 MP4,由 XMP 里的 Container:Directory 标明视频长度。
/// Google 相册 / 安卓相册能播放;苹果「照片」只把它当静态 JPEG(实况照片是
/// HEIC/JPEG + MOV 两个文件,见 RecordingExporter)。
public enum MotionPhoto {

    /// XMP APP1 段的命名空间前缀(含结尾 NUL,固定 29 字节)。
    static let xmpHeader = Data("http://ns.adobe.com/xap/1.0/".utf8) + Data([0])

    /// 生成 Motion Photo XMP。
    /// - Parameters:
    ///   - videoLength: 拼在 JPEG 之后的 MP4 字节数。
    ///   - presentationTimestampUs: 主图对应的视频时间点(微秒);未知传 -1。
    public static func xmp(videoLength: Int, presentationTimestampUs: Int64) -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Ringgo">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
            xmlns:Container="http://ns.google.com/photos/1.0/container/"
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
            GCamera:MotionPhoto="1"
            GCamera:MotionPhotoVersion="1"
            GCamera:MotionPhotoPresentationTimestampUs="\(presentationTimestampUs)"
            GCamera:MicroVideo="1"
            GCamera:MicroVideoVersion="1"
            GCamera:MicroVideoOffset="\(videoLength)"
            GCamera:MicroVideoPresentationTimestampUs="\(presentationTimestampUs)">
           <Container:Directory>
            <rdf:Seq>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/>
             </rdf:li>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="\(videoLength)" Item:Padding="0"/>
             </rdf:li>
            </rdf:Seq>
           </Container:Directory>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
    }

    /// 在 JPEG 的 SOI(及紧随的 APP0/APP1 段)之后插入一个 XMP APP1 段。
    /// 输入必须是不含 XMP 的 JPEG(由 ImageIO 新编码而来);非 JPEG 返回 nil。
    public static func insertXMP(_ xmp: String, intoJPEG jpeg: Data) -> Data? {
        let bytes = [UInt8](jpeg)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        let payload = xmpHeader + Data(xmp.utf8)
        let segmentLength = payload.count + 2 // 长度字段自身也计入
        guard segmentLength <= 0xFFFF else { return nil }

        // 跳过开头的 APP0(JFIF)/ APP1(Exif)段,XMP 放在它们之后更合规范
        var insertAt = 2
        while insertAt + 4 <= bytes.count, bytes[insertAt] == 0xFF,
              bytes[insertAt + 1] == 0xE0 || bytes[insertAt + 1] == 0xE1 {
            let length = Int(bytes[insertAt + 2]) << 8 | Int(bytes[insertAt + 3])
            guard length >= 2, insertAt + 2 + length <= bytes.count else { break }
            insertAt += 2 + length
        }

        var segment = Data([0xFF, 0xE1, UInt8(segmentLength >> 8), UInt8(segmentLength & 0xFF)])
        segment.append(payload)
        var result = Data(bytes[0..<insertAt])
        result.append(segment)
        result.append(contentsOf: bytes[insertAt...])
        return result
    }

    /// 拼装完整 Motion Photo:带 XMP 的 JPEG + MP4。
    public static func assemble(jpeg: Data, video: Data, presentationTimestampUs: Int64) -> Data? {
        let meta = xmp(videoLength: video.count, presentationTimestampUs: presentationTimestampUs)
        guard var result = insertXMP(meta, intoJPEG: jpeg) else { return nil }
        result.append(video)
        return result
    }
}
