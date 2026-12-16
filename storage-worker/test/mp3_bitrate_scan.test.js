// Eigene Dateien
import { scanMp3Bitrates } from "../src/mp3_bitrate_scan.js";

const bitrateIndexesByVersion = { // Bitraten-Index je kbit/s und MPEG-Version, Layer III
  mpeg1: new Map([[32, 1], [64, 5], [128, 9], [192, 11], [256, 13], [320, 14]]),
  mpeg2: new Map([[8, 1], [64, 8], [160, 14]]),
  mpeg25: new Map([[8, 1], [64, 8], [160, 14]]),
};
const layer1BitrateIndexesByVersion = { // Bitraten-Index je kbit/s und MPEG-Version, Layer I
  mpeg1: new Map([[128, 4]]),
  mpeg2: new Map([[224, 13]]),
  mpeg25: new Map([[64, 4]]),
};
const layer2BitrateIndexesByVersion = { // Bitraten-Index je kbit/s und MPEG-Version, Layer II
  mpeg1: new Map([[64, 4], [192, 10]]),
  mpeg2: new Map([[64, 8]]),
};
const versionBitsByVersion = { mpeg1: 0b11, mpeg2: 0b10, mpeg25: 0b00 }; // Versionsbits im Frame-Kopf
const sampleRatesByVersion = { // Abtastraten in Hz je Index und MPEG-Version
  mpeg1: [44100, 48000, 32000],
  mpeg2: [22050, 24000, 16000],
  mpeg25: [11025, 12000, 8000],
};
const sideInformationBytes = { // Side-Info-Länge je MPEG-Version und Kanalzahl
  mpeg1: { stereo: 32, mono: 17 },
  mpeg2: { stereo: 17, mono: 9 },
  mpeg25: { stereo: 17, mono: 9 },
};
const appleId3TagBytes = 4096; // Länge des ID3v2-Tags samt Kopf in Apple-Exporten
const xingFieldBytes = [[0x01, 4], [0x02, 4], [0x04, 100], [0x08, 4]]; // Flag und Länge der optionalen Xing-Felder
const lameFieldsBeforeDelayBytes = 12; // Revision bis ABR-Bitrate zwischen Encoder-Kennung und Delay
const layer2FrameBytes = 522; // Länge eines MPEG-1-Layer-II-Frames mit 160 kbit/s bei 44,1 kHz
const junk = new Uint8Array(50).fill(0xab); // Datenmüll ohne Sync-Byte zwischen zwei Frames
const binaryWithFrameHeaders = repeatBytes( // Binärdaten wie ein Cover, mit 20 losen Frame-Köpfen
  concatBytes(new Uint8Array([0xff, 0xfb, 0x90, 0x00]), Uint8Array.from({ length: 256 }, (_, index) => index)),
  20,
);
const apeHasHeaderFlag = 0x80000000; // Flag-Bit im APE-Tag: das Tag hat einen Kopf
const apeIsHeaderFlag = 0x20000000; // Flag-Bit im APE-Tag: dieser Block ist der Kopf
const apeBinaryItemFlags = 0b10; // Element-Flags im APE-Tag für binären Inhalt
const freeFormatFrame = concatBytes(new Uint8Array([0xff, 0xfb, 0x00, 0x00]), new Uint8Array(600)); // Layer-III-Frame im freien Format (Bitraten-Index 0)
const jpegCover = concatBytes( // Cover mit ICC-APP2- und COM-Marker, die wie zwei Frame-Köpfe aussehen
  new Uint8Array([0xff, 0xd8, 0xff, 0xe2, 0x00, 0x0b]),
  encodeAscii("ICC_PROFILE\x00"),
  new Uint8Array(100),
  new Uint8Array([0xff, 0xfe, 0x00, 0x09]),
  encodeAscii("comment"),
  new Uint8Array([0xff, 0xd9]),
);
const tagPaddingBytes = 4096; // Nullbytes hinter einem Tag, die noch zum Tag zählen
const printLine = typeof print === "function" ? print : console.log; // Ausgabe in jsc oder Node

const testCases = [ // Name und Ablauf je Testfall, Fälle aus test_mp3_bitrate_scan.py der Toolchain
  ["constant bitrate after apple-style ID3 tag", () => {
    const id3v2Tag = buildId3v2Tag(appleId3TagBytes - 10);
    const mp3Bytes = concatBytes(id3v2Tag, repeatBytes(buildFrame(320), 20));
    expectScan(mp3Bytes, { frameCount: 20, bitrates: [320], hasBitrateHeader: false });
  }],
  ["variable bitrate with Xing header skips header frame", () => {
    const musicFrames = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(256), 2),
      buildFrame(192, { hasPadding: true }),
    );
    const mp3Bytes = concatBytes(buildId3v2Tag(100), buildHeaderFrame("Xing", 64), musicFrames);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [192, 256, 320], hasBitrateHeader: true });
  }],
  ["variable bitrate without header", () => {
    const mp3Bytes = concatBytes(buildFrame(128), buildFrame(320), buildFrame(128));
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [128, 320], hasBitrateHeader: false });
  }],
  ["Info header with other bitrate stays constant for every side information length", () => {
    for (const version of ["mpeg1", "mpeg2", "mpeg25"]) {
      for (const isMono of [false, true]) {
        const musicBitrate = version === "mpeg1" ? 128 : 160;
        const headerFrame = buildHeaderFrame("Info", 64, { version, isMono });
        const musicFrames = repeatBytes(buildFrame(musicBitrate, { version, isMono }), 3);
        const expected = { frameCount: 3, bitrates: [musicBitrate], hasBitrateHeader: true };
        expectScan(concatBytes(headerFrame, musicFrames), expected, `${version} mono=${isMono}`);
      }
    }
  }],
  ["VBRI header is skipped", () => {
    const payload = concatBytes(new Uint8Array(32), encodeAscii("VBRI"));
    const vbriFrame = buildFrame(128, { payload });
    const mp3Bytes = concatBytes(vbriFrame, repeatBytes(buildFrame(320), 4));
    expectScan(mp3Bytes, { frameCount: 4, bitrates: [320], hasBitrateHeader: true });
  }],
  ["MPEG-2 mono finds Xing after short side information", () => {
    const options = { version: "mpeg2", isMono: true };
    const headerFrame = buildHeaderFrame("Xing", 8, options);
    const musicFrames = concatBytes(
      repeatBytes(buildFrame(64, options), 2),
      buildFrame(160, options),
    );
    const mp3Bytes = concatBytes(headerFrame, musicFrames);
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [64, 160], hasBitrateHeader: true });
  }],
  ["ID3v2 footer and trailing tags are not frames", () => {
    const trailingTags = concatBytes(
      encodeAscii("APETAGEX"),
      new Uint8Array(24),
      encodeAscii("TAG"),
      new Uint8Array(125),
    );
    const id3v2Tag = buildId3v2Tag(50, { hasFooter: true });
    const mp3Bytes = concatBytes(id3v2Tag, repeatBytes(buildFrame(320), 4), trailingTags);
    expectScan(mp3Bytes, { frameCount: 4, bitrates: [320], hasBitrateHeader: false });
  }],
  ["false sync before first frame and truncated last frame are skipped", () => {
    const falseSync = concatBytes(new Uint8Array([0xff, 0xfb, 0x90, 0x00]), new Uint8Array(20));
    const mp3Bytes = concatBytes(
      new Uint8Array(10),
      new Uint8Array([0xff, 0x00]),
      falseSync,
      repeatBytes(buildFrame(256), 3),
      buildFrame(256).subarray(0, 100),
    );
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [256], hasBitrateHeader: false });
  }],
  ["frames of other MPEG version are not counted", () => {
    const mp3Bytes = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(64, { version: "mpeg2" }), 2),
    );
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
  }],
  ["scan continues after frames of other MPEG version in the middle", () => {
    const mp3Bytes = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(64, { version: "mpeg2" }), 2),
      repeatBytes(buildFrame(320), 2),
    );
    expectScan(mp3Bytes, { frameCount: 5, bitrates: [320], hasBitrateHeader: false });
  }],
  ["scan continues after frames of other sample rate in the middle", () => {
    const mp3Bytes = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(320, { sampleRateIndex: 1 }), 2),
      repeatBytes(buildFrame(320), 2),
    );
    expectScan(mp3Bytes, { frameCount: 5, bitrates: [320], hasBitrateHeader: false });
  }],
  ["three frames of other MPEG version in the middle are invalid", () => {
    const mp3Bytes = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(64, { version: "mpeg2" }), 3),
      repeatBytes(buildFrame(320), 2),
    );
    expectScan(mp3Bytes, null);
  }],
  ["three frames of other sample rate at the end are invalid", () => {
    const mp3Bytes = concatBytes(
      repeatBytes(buildFrame(320), 3),
      repeatBytes(buildFrame(320, { sampleRateIndex: 1 }), 3),
    );
    expectScan(mp3Bytes, null);
  }],
  ["variable bitrate behind few frames of other sample rate is invalid", () => {
    const firstFrames = repeatBytes(buildFrame(256, { sampleRateIndex: 1 }), 3);
    const variableFrames = repeatBytes(concatBytes(buildFrame(320), buildFrame(192)), 100);
    expectScan(concatBytes(firstFrames, variableFrames), null);
  }],
  ["junk byte before variable bitrate of other sample rate is invalid", () => {
    const firstFrames = repeatBytes(buildFrame(256, { sampleRateIndex: 1 }), 3);
    const variableFrames = repeatBytes(concatBytes(buildFrame(320), buildFrame(192)), 100);
    expectScan(concatBytes(firstFrames, new Uint8Array(1), variableFrames), null);
  }],
  ["junk after every frame is invalid", () => {
    const junkByte = new Uint8Array(1);
    const junkSeparatedFrames = repeatBytes(
      concatBytes(buildFrame(320), junkByte, buildFrame(192), junkByte),
      10,
    );
    const firstFrames = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(firstFrames, junkSeparatedFrames, buildFrame(320)), null, "Frame am Ende");
    expectScan(concatBytes(firstFrames, junkSeparatedFrames), null, "Müll am Ende");
  }],
  ["frames of other MPEG version count over the whole file", () => {
    const otherVersionFrames = repeatBytes(buildFrame(64, { version: "mpeg2" }), 2);
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const mp3Bytes = concatBytes(ownFrames, otherVersionFrames, ownFrames, otherVersionFrames, ownFrames);
    expectScan(mp3Bytes, null);
  }],
  ["frame of other MPEG version and junk behind it count together", () => {
    const otherVersionFrame = buildFrame(64, { version: "mpeg2" });
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const mp3Bytes = concatBytes(ownFrames, otherVersionFrame, junk, ownFrames);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false }, "2 Abweichungen");
    expectScan(concatBytes(mp3Bytes, otherVersionFrame), null, "3 Abweichungen");
  }],
  ["two junk gaps are valid and three are invalid", () => {
    const ownFrames = repeatBytes(buildFrame(320), 2);
    const mp3Bytes = concatBytes(ownFrames, junk, ownFrames, junk, ownFrames);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false }, "2 Lücken");
    expectScan(concatBytes(mp3Bytes, junk, ownFrames), null, "3 Lücken");
  }],
  ["junk before frames of other MPEG version at the end is invalid", () => {
    const otherVersionFrames = repeatBytes(buildFrame(64, { version: "mpeg2" }), 2);
    expectScan(concatBytes(repeatBytes(buildFrame(320), 3), junk, otherVersionFrames), null);
  }],
  ["lone header of other MPEG version does not hide the next frame", () => {
    const loneHeader = buildFrame(64, { version: "mpeg2" }).subarray(0, 4);
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const mp3Bytes = concatBytes(ownFrames, loneHeader, buildFrame(192), ownFrames);
    expectScan(mp3Bytes, { frameCount: 7, bitrates: [192, 320], hasBitrateHeader: false });
  }],
  ["joined files with tags between stay valid", () => {
    const tagsBetween = concatBytes(encodeAscii("TAG"), new Uint8Array(125), buildId3v2Tag(200));
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const mp3Bytes = concatBytes(ownFrames, tagsBetween, ownFrames);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["binary ID3v2 tag between two segments stays valid", () => {
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const mp3Bytes = concatBytes(ownFrames, buildBinaryId3v2Tag(binaryWithFrameHeaders), ownFrames);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["ID3v1 and binary ID3v2 tag between two segments count twice", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const id3v1Tag = concatBytes(encodeAscii("TAG"), new Uint8Array(125));
    const mp3Bytes = concatBytes(segment, id3v1Tag, buildBinaryId3v2Tag(binaryWithFrameHeaders), segment);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false }, "2 Abweichungen");
    expectScan(concatBytes(mp3Bytes, junk, segment), null, "3 Abweichungen");
  }],
  ["tag chains in the middle stay valid", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const id3v2Tag = buildBinaryId3v2Tag(binaryWithFrameHeaders);
    const apeTag = buildApeTag(buildApeCoverItem(binaryWithFrameHeaders), { hasHeader: true });
    const expected = { frameCount: 6, bitrates: [320], hasBitrateHeader: false };
    expectScan(concatBytes(segment, id3v2Tag, id3v2Tag, segment), expected, "ID3v2 vor ID3v2");
    expectScan(concatBytes(segment, id3v2Tag, apeTag, segment), expected, "ID3v2 vor APE");
  }],
  ["binary ID3v2 tag before APE tag at the end stays constant", () => {
    const apeTag = buildApeTag(buildApeCoverItem(binaryWithFrameHeaders), { hasHeader: true });
    const id3v2Tag = buildBinaryId3v2Tag(binaryWithFrameHeaders);
    const mp3Bytes = concatBytes(repeatBytes(buildFrame(320), 3), id3v2Tag, apeTag);
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
  }],
  ["ID3v2 tag with footer in the middle stays constant", () => {
    const id3v2Tag = buildBinaryId3v2Tag(binaryWithFrameHeaders, { hasFooter: true });
    const ownFrames = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(ownFrames, id3v2Tag, ownFrames), { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["APE footer pointing before the current position is junk", () => {
    const backwardFooter = buildApeBlock(32 + 2 * buildFrame(320).length, 0);
    const ownFrames = repeatBytes(buildFrame(320), 5);
    expectScan(concatBytes(ownFrames, backwardFooter, ownFrames), { frameCount: 10, bitrates: [320], hasBitrateHeader: false });
  }],
  ["APE footer with header flag but without header is junk", () => {
    const items = buildApeCoverItem(binaryWithFrameHeaders);
    const footer = buildApeBlock(items.length + 32, apeHasHeaderFlag);
    const ownFrames = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(ownFrames, new Uint8Array(32), items, footer, ownFrames), null);
  }],
  ["three ID3v2 tags in a row in the middle are invalid", () => {
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const id3v2Tag = buildId3v2Tag(100);
    expectScan(concatBytes(ownFrames, id3v2Tag, id3v2Tag, id3v2Tag, ownFrames), null);
  }],
  ["binary APE tag at the end stays valid", () => {
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const expected = { frameCount: 3, bitrates: [320], hasBitrateHeader: false };
    for (const hasHeader of [true, false]) {
      const apeTag = buildApeTag(buildApeCoverItem(binaryWithFrameHeaders), { hasHeader });
      const id3v1Tag = concatBytes(encodeAscii("TAG"), new Uint8Array(125));
      expectScan(concatBytes(ownFrames, apeTag), expected, `Kopf ${hasHeader}`);
      expectScan(concatBytes(ownFrames, apeTag, id3v1Tag), expected, `Kopf ${hasHeader} mit ID3v1`);
    }
  }],
  ["ID3v2 tag with size ending mid-stream does not hide frames", () => {
    const fakeSize = encodeSynchsafe(buildFrame(192).length + 500);
    const fakeTagHeader = concatBytes(encodeAscii("ID3"), new Uint8Array([4, 0, 0]), fakeSize);
    const ownFrames = repeatBytes(buildFrame(320), 3);
    const nonSilentFrames = repeatBytes(buildFrame(320, { payload: repeatBytes(junk, 20) }), 3);
    const mp3Bytes = concatBytes(ownFrames, fakeTagHeader, buildFrame(192), nonSilentFrames);
    expectScan(mp3Bytes, { frameCount: 7, bitrates: [192, 320], hasBitrateHeader: false });
  }],
  ["joined segments with two tags are valid and three are invalid", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const tag = buildBinaryId3v2Tag(binaryWithFrameHeaders);
    const expected = { frameCount: 9, bitrates: [320], hasBitrateHeader: false };
    expectScan(concatBytes(segment, tag, segment, tag, segment), expected, "2 Tags");
    expectScan(concatBytes(segment, tag, segment, tag, segment, tag, segment), null, "3 Tags");
  }],
  ["ID3v1 tag at the end counts nothing", () => {
    const ownFrames = repeatBytes(buildFrame(320), 2);
    const id3v1Tag = concatBytes(encodeAscii("TAG"), new Uint8Array(125));
    const mp3Bytes = concatBytes(ownFrames, junk, ownFrames, junk, ownFrames, id3v1Tag);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["frames of other layers and free format count like frame headers", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const expected = { frameCount: 6, bitrates: [320], hasBitrateHeader: false };
    const foreignFrames = [["Layer I", buildLayer1Frame(128)], ["Layer II", buildLayer2Frame(192)], ["freies Format", freeFormatFrame]];
    for (const [label, foreignFrame] of foreignFrames) {
      expectScan(concatBytes(segment, foreignFrame, segment), expected, `${label} einmal`);
      expectScan(concatBytes(segment, foreignFrame, buildLayer2Frame(64), segment), null, `${label} zweimal`);
      expectScan(concatBytes(segment, repeatBytes(foreignFrame, 3)), null, `${label} am Ende`);
    }
  }],
  ["loose headers of other layers count nothing", () => {
    const looseHeaders = repeatBytes(
      concatBytes(buildLayer1Frame(128).subarray(0, 4), junk, buildLayer2Frame(192).subarray(0, 4), junk),
      3,
    );
    const ownFrames = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(ownFrames, looseHeaders, ownFrames), { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["truncated last frame counts nothing", () => {
    const ownFrames = repeatBytes(buildFrame(320), 2);
    const truncatedFrame = buildFrame(320).subarray(0, 100);
    const mp3Bytes = concatBytes(ownFrames, junk, ownFrames, junk, ownFrames, truncatedFrame);
    expectScan(mp3Bytes, { frameCount: 6, bitrates: [320], hasBitrateHeader: false });
  }],
  ["truncated frame does not hide frames behind it", () => {
    const truncatedHeader = buildFrame(320).subarray(0, 4);
    const mp3Bytes = concatBytes(repeatBytes(buildFrame(128), 50), truncatedHeader, repeatBytes(buildFrame(32), 9));
    expectScan(mp3Bytes, { frameCount: 59, bitrates: [32, 128], hasBitrateHeader: false });
  }],
  ["truncated frame with frames behind it counts its header and the gap", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const truncatedThenFrames = concatBytes(segment, buildFrame(320).subarray(0, 4), repeatBytes(buildFrame(32), 9));
    expectScan(truncatedThenFrames, { frameCount: 12, bitrates: [32, 320], hasBitrateHeader: false });
    expectScan(concatBytes(segment, junk, truncatedThenFrames), null, "mit Lücke davor");
  }],
  ["loose frame headers behind a truncated last frame count", () => {
    const truncatedEnd = concatBytes(repeatBytes(buildFrame(320), 20), buildFrame(320).subarray(0, 4));
    const looseFrame = concatBytes(buildFrame(32), new Uint8Array(1));
    const expected = { frameCount: 20, bitrates: [320], hasBitrateHeader: false };
    expectScan(concatBytes(truncatedEnd, repeatBytes(looseFrame, 2), new Uint8Array(10)), expected, "2 lose Frames");
    expectScan(concatBytes(truncatedEnd, repeatBytes(looseFrame, 9), new Uint8Array(10)), null, "9 lose Frames");
  }],
  ["padded frames of other layers count with their padding", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const expected = { frameCount: 6, bitrates: [320], hasBitrateHeader: false };
    const paddedFrames = [
      ["MPEG-1 Layer II", buildLayer2Frame(192, { hasPadding: true })],
      ["MPEG-2 Layer II", buildLayer2Frame(64, { version: "mpeg2", sampleRateIndex: 1, hasPadding: true })],
      ["MPEG-1 Layer I", buildLayer1Frame(128, { hasPadding: true })],
      ["MPEG-2 Layer I", buildLayer1Frame(224, { version: "mpeg2", hasPadding: true })],
      ["MPEG-2.5 Layer I", buildLayer1Frame(64, { version: "mpeg25", hasPadding: true })],
    ];
    for (const [label, paddedFrame] of paddedFrames) {
      expectScan(concatBytes(segment, paddedFrame, segment), expected, `${label} einmal`);
      expectScan(concatBytes(segment, paddedFrame, paddedFrame, segment), null, `${label} zweimal`);
    }
  }],
  ["header with reserved version in a gap counts nothing", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const reservedVersionHeader = new Uint8Array([0xff, 0xed, 0x90, 0x00]);
    const mp3Bytes = concatBytes(segment, reservedVersionHeader, junk, segment, junk, segment);
    expectScan(mp3Bytes, { frameCount: 9, bitrates: [320], hasBitrateHeader: false });
  }],
  ["frames with alternating padding stay constant", () => {
    const alternatingFrames = repeatBytes(concatBytes(buildFrame(320), buildFrame(320, { hasPadding: true })), 5);
    const segment = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(segment, alternatingFrames, segment), { frameCount: 16, bitrates: [320], hasBitrateHeader: false });
  }],
  ["zero bytes behind a tag belong to the tag", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const expected = { frameCount: 9, bitrates: [320], hasBitrateHeader: false };
    const tags = [
      ["ID3v2.3", buildBinaryId3v2Tag(buildApicFrame(jpegCover), { version: 3 })],
      ["APE", buildApeTag(buildApeCoverItem(jpegCover), { hasHeader: true })],
    ];
    for (const paddingBytes of [1, tagPaddingBytes]) {
      for (const [label, tag] of tags) {
        const paddedTag = concatBytes(tag, new Uint8Array(paddingBytes));
        expectScan(concatBytes(segment, paddedTag, segment, junk, segment), expected, `${label} + ${paddingBytes}`);
        expectScan(concatBytes(segment, paddedTag, segment, junk, segment, junk, segment), null, `${label} + ${paddingBytes} + 2 Lücken`);
      }
    }
  }],
  ["tag with too many zero bytes or junk behind them is junk", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const tag = buildBinaryId3v2Tag(buildApicFrame(jpegCover), { version: 3 });
    expectScan(concatBytes(segment, tag, new Uint8Array(tagPaddingBytes + 1), segment), null, "zu viele Nullbytes");
    expectScan(concatBytes(segment, tag, new Uint8Array(1), junk, segment), null, "Datenmüll");
  }],
  ["zero bytes behind a tag may lead to the end or another tag", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const id3v1Tag = concatBytes(encodeAscii("TAG"), new Uint8Array(125));
    const coverId3v2Tag = buildBinaryId3v2Tag(buildApicFrame(jpegCover), { version: 3 });
    const coverApeTag = buildApeTag(buildApeCoverItem(jpegCover), { hasHeader: true });
    const binaryId3v2Tag = buildBinaryId3v2Tag(binaryWithFrameHeaders);
    const cases = [
      [concatBytes(segment, junk, segment, coverId3v2Tag, new Uint8Array(1)), 6],
      [concatBytes(segment, junk, segment, coverId3v2Tag, new Uint8Array(1), id3v1Tag), 6],
      [concatBytes(segment, coverId3v2Tag, new Uint8Array(1), coverApeTag, segment), 6],
      [concatBytes(segment, binaryId3v2Tag, new Uint8Array(100)), 3],
      [concatBytes(segment, binaryId3v2Tag, new Uint8Array(200), id3v1Tag), 3],
      [concatBytes(segment, coverId3v2Tag, new Uint8Array(200), coverApeTag, segment), 6],
      [concatBytes(segment, coverApeTag, new Uint8Array(200), coverId3v2Tag, segment), 6],
    ];
    for (const [index, [mp3Bytes, frameCount]] of cases.entries()) {
      expectScan(mp3Bytes, { frameCount, bitrates: [320], hasBitrateHeader: false }, `Fall ${index}`);
    }
  }],
  ["truncated last frame before tags at the end counts only the tag", () => {
    const segment = repeatBytes(buildFrame(320), 3);
    const apeTag = buildApeTag(buildApeCoverItem(jpegCover), { hasHeader: true });
    const id3v1Tag = concatBytes(encodeAscii("TAG"), new Uint8Array(125));
    const expected = { frameCount: 6, bitrates: [320], hasBitrateHeader: false };
    expectScan(concatBytes(segment, junk, segment, buildFrame(320).subarray(0, 300), apeTag, id3v1Tag), expected, "mit ID3v1");
    expectScan(concatBytes(segment, junk, segment, buildFrame(320).subarray(0, 4), junk, apeTag), expected, "mit Müll");
  }],
  ["file with only ID3v2 tag is invalid", () => {
    expectScan(buildId3v2Tag(300), null);
  }],
  ["scan continues after broken bytes in the middle", () => {
    const brokenBytes = concatBytes(
      new Uint8Array(10).fill(0xab),
      new Uint8Array([0xff, 0xfb, 0x90, 0x00]),
      new Uint8Array(36).fill(0xab),
    );
    const quietStart = concatBytes(
      buildHeaderFrame("Xing", 64),
      repeatBytes(buildFrame(32), 4),
    );
    const mp3Bytes = concatBytes(
      quietStart,
      brokenBytes,
      repeatBytes(buildFrame(320), 5),
      repeatBytes(buildFrame(256), 2),
    );
    expectScan(mp3Bytes, { frameCount: 11, bitrates: [32, 256, 320], hasBitrateHeader: true });
  }],
  ["single frame file", () => {
    expectScan(buildFrame(320), { frameCount: 1, bitrates: [320], hasBitrateHeader: false });
  }],
  ["empty file is invalid", () => {
    expectScan(new Uint8Array(0), null);
  }],
  ["file without frames is invalid", () => {
    expectScan(concatBytes(buildId3v2Tag(20), new Uint8Array(500)), null);
  }],
  ["free format is invalid", () => {
    const freeFormatHeader = new Uint8Array([0xff, 0xfb, 0x00, 0x00]);
    expectScan(concatBytes(freeFormatHeader, new Uint8Array(400)), null);
  }],
  ["layer II only is invalid", () => {
    const layer2Frame = new Uint8Array(layer2FrameBytes);
    layer2Frame.set([0xff, 0xfd, 0x90, 0x00]);
    expectScan(repeatBytes(layer2Frame, 5), null);
  }],
  ["frames with sample rate and channels of the first frame are counted", () => {
    const options = { isMono: true, sampleRateIndex: 1 };
    const monoBytes = concatBytes(
      repeatBytes(buildFrame(128, options), 2),
      buildFrame(320, options),
    );
    expectScan(monoBytes, { frameCount: 3, bitrates: [128, 320], hasBitrateHeader: false });
    const stereoBytes = repeatBytes(buildFrame(320), 2);
    expectScan(stereoBytes, { frameCount: 2, bitrates: [320], hasBitrateHeader: false });
  }],
  ["LAME tag after all Xing fields", () => {
    const mp3Bytes = concatBytes(
      buildLameHeaderFrame("LAME3.100", 576, 1234),
      repeatBytes(buildFrame(320), 2),
      buildFrame(256),
    );
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [256, 320], hasBitrateHeader: true });
  }],
  ["LAME tag offset follows Xing flags", () => {
    for (const flags of [0x00, 0x01, 0x03, 0x07, 0x0f]) {
      const headerFrame = buildLameHeaderFrame("Lavc61.19", 576, 4095, { flags });
      const mp3Bytes = concatBytes(headerFrame, repeatBytes(buildFrame(320), 2));
      const expected = { frameCount: 2, bitrates: [320], hasBitrateHeader: true };
      expectScan(mp3Bytes, expected, `flags=${flags}`);
    }
  }],
  ["Xing header without LAME tag and file without header", () => {
    const withHeader = concatBytes(
      buildHeaderFrame("Xing", 64),
      repeatBytes(buildFrame(320), 2),
    );
    expectScan(withHeader, { frameCount: 2, bitrates: [320], hasBitrateHeader: true });
    const withoutHeader = repeatBytes(buildFrame(320), 2);
    expectScan(withoutHeader, { frameCount: 2, bitrates: [320], hasBitrateHeader: false });
  }],
  ["LAME tag with unprintable identifier", () => {
    const headerFrame = buildLameHeaderFrame("\x01\x02garbage", 576, 0);
    const mp3Bytes = concatBytes(headerFrame, repeatBytes(buildFrame(320), 2));
    expectScan(mp3Bytes, { frameCount: 2, bitrates: [320], hasBitrateHeader: true });
  }],
  ["LAME tag cut off by short header frame", () => {
    const options = { kilobitsPerSecond: 32 };
    const fullHeaderFrame = buildLameHeaderFrame("LAME3.100", 576, 100, options);
    const headerFrame = fullHeaderFrame.subarray(0, buildFrame(32).length);
    const mp3Bytes = concatBytes(headerFrame, repeatBytes(buildFrame(320), 2));
    expectScan(mp3Bytes, { frameCount: 2, bitrates: [320], hasBitrateHeader: true });
  }],
  ["Lavf Info header with lower bitrate before CBR 320 stays constant", () => {
    const headerFrame = buildLameHeaderFrame("Lavf61.7", 576, 1000);
    const mp3Bytes = concatBytes(headerFrame, repeatBytes(buildFrame(320), 10));
    expectScan(mp3Bytes, { frameCount: 10, bitrates: [320], hasBitrateHeader: true });
  }],
  ["LAME Info header with same bitrate before CBR 320 stays constant", () => {
    const options = { kilobitsPerSecond: 320 };
    const headerFrame = buildLameHeaderFrame("LAME3.100", 576, 1000, options);
    const mp3Bytes = concatBytes(headerFrame, repeatBytes(buildFrame(320), 10));
    expectScan(mp3Bytes, { frameCount: 10, bitrates: [320], hasBitrateHeader: true });
  }],
  ["MPEG-2.5 constant and variable bitrate", () => {
    const options = { version: "mpeg25" };
    const constantBytes = repeatBytes(buildFrame(64, options), 5);
    expectScan(constantBytes, { frameCount: 5, bitrates: [64], hasBitrateHeader: false });
    const variableBytes = concatBytes(
      buildHeaderFrame("Xing", 8, options),
      repeatBytes(buildFrame(64, options), 2),
      buildFrame(160, options),
    );
    expectScan(variableBytes, { frameCount: 3, bitrates: [64, 160], hasBitrateHeader: true });
  }],
  ["two ID3v2 tags in a row are skipped", () => {
    const mp3Bytes = concatBytes(
      buildId3v2Tag(30),
      buildId3v2Tag(40, { hasFooter: true }),
      repeatBytes(buildFrame(320), 3),
    );
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
  }],
  ["ID3v2 tag with invalid size is searched through", () => {
    const sizeWithHighBit = new Uint8Array([4, 0, 0, 0x80, 0, 0, 0]);
    const brokenTag = concatBytes(encodeAscii("ID3"), sizeWithHighBit);
    const mp3Bytes = concatBytes(brokenTag, repeatBytes(buildFrame(320), 3));
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
  }],
  ["first frame later than 64 KB after the tags is invalid", () => {
    const frames = repeatBytes(buildFrame(320), 3);
    expectScan(concatBytes(new Uint8Array(70000), frames), null);
  }],
  ["ID3v2 footer counts towards the 64 KB search window", () => {
    const id3v2Tag = buildId3v2Tag(50, { hasFooter: true });
    const frames = repeatBytes(buildFrame(320), 3);
    const nearBytes = concatBytes(id3v2Tag, new Uint8Array(65530), frames);
    expectScan(nearBytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
    expectScan(concatBytes(id3v2Tag, new Uint8Array(65536), frames), null);
  }],
  ["sync bytes before the first frame are skipped", () => {
    const syncBytes = new Uint8Array(1000).fill(0xff);
    const mp3Bytes = concatBytes(syncBytes, repeatBytes(buildFrame(320), 3));
    expectScan(mp3Bytes, { frameCount: 3, bitrates: [320], hasBitrateHeader: false });
  }],
];

runTests();

function runTests() {
  const failedNames = [];
  for (const [name, runTest] of testCases) {
    try {
      runTest();
      printLine(`ok   ${name}`);
    } catch (error) {
      failedNames.push(name);
      printLine(`FAIL ${name}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  printLine(`${testCases.length - failedNames.length}/${testCases.length} Tests grün`);
  if (failedNames.length > 0) throw new Error(`${failedNames.length} Tests fehlgeschlagen`);
}

function expectScan(mp3Bytes, expected, label = "") {
  const bitrateScan = scanMp3Bitrates(mp3Bytes);
  const actualText = JSON.stringify(bitrateScan);
  const expectedText = JSON.stringify(
    expected === null ? null : { ...expected, isVariableBitrate: expected.bitrates.length > 1 },
  );
  if (actualText !== expectedText) {
    throw new Error(`${label} erwartet ${expectedText}, bekommen ${actualText}`.trim());
  }
}

function buildFrame(
  kilobitsPerSecond,
  {
    version = "mpeg1",
    isMono = false,
    payload = new Uint8Array(0),
    hasPadding = false,
    sampleRateIndex = 0,
  } = {},
) {
  const bitrateIndex = bitrateIndexesByVersion[version].get(kilobitsPerSecond);
  const sampleRate = sampleRatesByVersion[version][sampleRateIndex];
  const samplesPerFrame = version === "mpeg1" ? 1152 : 576;
  const paddingBytes = hasPadding ? 1 : 0;
  const header = new Uint8Array([
    0xff,
    0xe0 | (versionBitsByVersion[version] << 3) | (0b01 << 1) | 1,
    (bitrateIndex << 4) | (sampleRateIndex << 2) | (paddingBytes << 1),
    isMono ? 0b11 << 6 : 0,
  ]);
  const frameBytes =
    Math.floor(((samplesPerFrame / 8) * kilobitsPerSecond * 1000) / sampleRate) + paddingBytes;
  const frame = new Uint8Array(Math.max(frameBytes, header.length + payload.length));
  frame.set(header);
  frame.set(payload, header.length);
  return frame;
}

function buildHeaderFrame(tag, kilobitsPerSecond, { version = "mpeg1", isMono = false } = {}) {
  const sideInformation = sideInformationBytes[version][isMono ? "mono" : "stereo"];
  const payload = concatBytes(
    new Uint8Array(sideInformation),
    encodeAscii(tag),
    new Uint8Array([0, 0, 0, 0x0f]),
  );
  return buildFrame(kilobitsPerSecond, { version, isMono, payload });
}

function buildLayer1Frame(kilobitsPerSecond, { version = "mpeg1", sampleRateIndex = 0, hasPadding = false } = {}) {
  const bitrateIndex = layer1BitrateIndexesByVersion[version].get(kilobitsPerSecond);
  const header = buildOtherLayerHeader(0b11, bitrateIndex, { version, sampleRateIndex, hasPadding });
  const slots = Math.floor((12 * kilobitsPerSecond * 1000) / sampleRatesByVersion[version][sampleRateIndex]) + (hasPadding ? 1 : 0);
  return concatBytes(header, new Uint8Array(slots * 4 - header.length));
}

/** Baut den Kopf eines Layer-I- oder Layer-II-Frames ohne CRC */
function buildOtherLayerHeader(layerBits, bitrateIndex, { version, sampleRateIndex, hasPadding }) {
  const thirdByte = (bitrateIndex << 4) | (sampleRateIndex << 2) | ((hasPadding ? 1 : 0) << 1);
  return new Uint8Array([0xff, 0xe0 | (versionBitsByVersion[version] << 3) | (layerBits << 1) | 1, thirdByte, 0x00]);
}

function buildLayer2Frame(kilobitsPerSecond, { version = "mpeg1", sampleRateIndex = 0, hasPadding = false } = {}) {
  const bitrateIndex = layer2BitrateIndexesByVersion[version].get(kilobitsPerSecond);
  const header = buildOtherLayerHeader(0b10, bitrateIndex, { version, sampleRateIndex, hasPadding });
  const frameBytes = Math.floor((144 * kilobitsPerSecond * 1000) / sampleRatesByVersion[version][sampleRateIndex]) + (hasPadding ? 1 : 0);
  return concatBytes(header, new Uint8Array(frameBytes - header.length));
}

function buildLameHeaderFrame(
  identifier,
  delay,
  padding,
  { flags = 0x0f, kilobitsPerSecond = 128 } = {},
) {
  const xingFields = xingFieldBytes
    .filter(([flag]) => (flags & flag) !== 0)
    .map(([, fieldBytes]) => new Uint8Array(fieldBytes));
  const identifierBytes = new Uint8Array(9);
  identifierBytes.set(encodeAscii(identifier).subarray(0, 9));
  const delayAndPadding = (delay << 12) | padding;
  const payload = concatBytes(
    new Uint8Array(sideInformationBytes.mpeg1.stereo),
    encodeAscii("Info"),
    new Uint8Array([0, 0, 0, flags]),
    ...xingFields,
    identifierBytes,
    new Uint8Array(lameFieldsBeforeDelayBytes),
    new Uint8Array([
      (delayAndPadding >> 16) & 0xff,
      (delayAndPadding >> 8) & 0xff,
      delayAndPadding & 0xff,
    ]),
  );
  return buildFrame(kilobitsPerSecond, { payload });
}

function buildId3v2Tag(bodyBytes, { hasFooter = false } = {}) {
  const flags = hasFooter ? 0x10 : 0;
  const size = new Uint8Array([
    (bodyBytes >> 21) & 0x7f,
    (bodyBytes >> 14) & 0x7f,
    (bodyBytes >> 7) & 0x7f,
    bodyBytes & 0x7f,
  ]);
  const footer = hasFooter
    ? concatBytes(encodeAscii("3DI"), new Uint8Array([4, 0, flags]), size)
    : new Uint8Array(0);
  const header = concatBytes(encodeAscii("ID3"), new Uint8Array([4, 0, flags]), size);
  return concatBytes(header, new Uint8Array(bodyBytes), footer);
}

function buildBinaryId3v2Tag(body, { hasFooter = false, version = 4 } = {}) {
  const flags = hasFooter ? 0x10 : 0;
  const footer = hasFooter
    ? concatBytes(encodeAscii("3DI"), new Uint8Array([version, 0, flags]), encodeSynchsafe(body.length))
    : new Uint8Array(0);
  return concatBytes(encodeAscii("ID3"), new Uint8Array([version, 0, flags]), encodeSynchsafe(body.length), body, footer);
}

/** Baut einen ID3v2.3-APIC-Frame mit dem JPEG-Bild [picture] als Titelbild */
function buildApicFrame(picture) {
  const apicBody = concatBytes(encodeAscii("\x00image/jpeg\x00\x03\x00"), picture);
  return concatBytes(encodeAscii("APIC"), encodeUint32LittleEndian(apicBody.length).reverse(), new Uint8Array(2), apicBody);
}

/** Kodiert [value] als 4 Bytes mit je 7 Bit wie im ID3v2-Kopf */
function encodeSynchsafe(value) {
  return new Uint8Array([(value >> 21) & 0x7f, (value >> 14) & 0x7f, (value >> 7) & 0x7f, value & 0x7f]);
}

function buildApeTag(items, { hasHeader }) {
  const tagBytes = items.length + 32;
  const flags = hasHeader ? apeHasHeaderFlag : 0;
  const header = hasHeader ? buildApeBlock(tagBytes, flags | apeIsHeaderFlag) : new Uint8Array(0);
  return concatBytes(header, items, buildApeBlock(tagBytes, flags));
}

/** Baut ein binäres APE-Element „Cover Art (Front)“ mit [value] */
function buildApeCoverItem(value) {
  return concatBytes(encodeUint32LittleEndian(value.length), encodeUint32LittleEndian(apeBinaryItemFlags), encodeAscii("Cover Art (Front)\x00"), value);
}

/** Baut den Kopf oder Footer eines APEv2-Tags mit [tagBytes] und [flags] */
function buildApeBlock(tagBytes, flags) {
  return concatBytes(encodeAscii("APETAGEX"), ...[2000, tagBytes, 1, flags].map(encodeUint32LittleEndian), new Uint8Array(8));
}

/** Kodiert [value] als 4 Bytes in Little Endian */
function encodeUint32LittleEndian(value) {
  return new Uint8Array([value & 0xff, (value >>> 8) & 0xff, (value >>> 16) & 0xff, (value >>> 24) & 0xff]);
}

/** Wiederholt [chunk] [count]-mal hintereinander */
function repeatBytes(chunk, count) {
  return concatBytes(...Array.from({ length: count }, () => chunk));
}

function concatBytes(...chunks) {
  const bytes = new Uint8Array(chunks.reduce((total, chunk) => total + chunk.length, 0));
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.length;
  }
  return bytes;
}

/** Kodiert [text] Zeichen für Zeichen als Bytes */
function encodeAscii(text) {
  return new Uint8Array([...text].map((character) => character.charCodeAt(0)));
}
