const id3v2HeaderBytes = 10; // Länge des ID3v2-Kopfs und seines Footers
const id3v2FooterFlag = 0x10; // Flag-Bit für einen Footer hinter dem ID3v2-Tag
const frameHeaderBytes = 4; // Länge eines MPEG-Frame-Kopfs
const syncByte = 0xff; // Erstes Byte jedes Frame-Kopfs
const mpeg1Version = 0b11; // Versionsbits von MPEG-1
const reservedVersion = 0b01; // Reservierte Versionsbits
const layer1 = 0b11; // Layer-Bits von Layer I
const layer3 = 0b01; // Layer-Bits von Layer III
const reservedLayer = 0b00; // Reservierte Layer-Bits
const monoChannelMode = 0b11; // Kanalmodus-Bits von Mono
const freeBitrateIndex = 0; // Bitraten-Index des freien Formats, nicht unterstützt
const badBitrateIndex = 15; // Ungültiger Bitraten-Index
const reservedSampleRateIndex = 3; // Reservierter Abtastraten-Index
const mpeg1SamplesPerFrame = 1152; // Samples je Layer-III-Frame bei MPEG-1
const mpeg2SamplesPerFrame = 576; // Samples je Layer-III-Frame bei MPEG-2 und 2.5
const mpeg1Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]; // kbit/s je Index, MPEG-1
const mpeg2Bitrates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]; // kbit/s je Index, MPEG-2 und 2.5
const bitratesByVersion = new Map([ // kbit/s-Tabelle je Versionsbits, Layer III
  [mpeg1Version, mpeg1Bitrates],
  [0b10, mpeg2Bitrates],
  [0b00, mpeg2Bitrates],
]);
const mpeg1Layer1Bitrates = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448]; // kbit/s je Index, MPEG-1 Layer I
const mpeg2Layer1Bitrates = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256]; // kbit/s je Index, MPEG-2 und 2.5 Layer I
const mpeg1Layer2Bitrates = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384]; // kbit/s je Index, MPEG-1 Layer II
const layer1BitratesByVersion = new Map([ // kbit/s-Tabelle je Versionsbits, Layer I
  [mpeg1Version, mpeg1Layer1Bitrates],
  [0b10, mpeg2Layer1Bitrates],
  [0b00, mpeg2Layer1Bitrates],
]);
const layer2BitratesByVersion = new Map([ // kbit/s-Tabelle je Versionsbits, Layer II
  [mpeg1Version, mpeg1Layer2Bitrates],
  [0b10, mpeg2Bitrates],
  [0b00, mpeg2Bitrates],
]);
const layer1SamplesPerFrame = 384; // Samples je Layer-I-Frame
const layer1SlotBytes = 4; // Länge eines Slots bei Layer I, Frame-Länge und Padding zählen in Slots
const layer2SamplesPerFrame = 1152; // Samples je Layer-II-Frame in allen Versionen
const sampleRatesByVersion = new Map([ // Abtastraten in Hz je Index und Version
  [mpeg1Version, [44100, 48000, 32000]],
  [0b10, [22050, 24000, 16000]],
  [0b00, [11025, 12000, 8000]],
]);
const mpeg1SideInformationBytes = { stereo: 32, mono: 17 }; // Länge der Side-Info bei MPEG-1 bis zur Xing-Kennung
const mpeg2SideInformationBytes = { stereo: 17, mono: 9 }; // Länge der Side-Info bei MPEG-2 und 2.5
const xingTags = ["Xing", "Info"]; // Kennungen eines Xing-Kopfs (VBR) bzw. Info-Kopfs (CBR)
const vbriTag = "VBRI"; // Kennung eines VBRI-Kopfs (Fraunhofer)
const vbriOffset = 36; // Abstand der VBRI-Kennung vom Frame-Anfang
const maximumSyncSearchBytes = 64 * 1024; // Suchbereich für den ersten Frame hinter den Tags
const maximumIrregularities = 2; // Abweichungen hinter dem ersten Frame (fremde Frames, Lücken, Tags, übersprungene Frame-Köpfe), die noch durchgehen
const id3v2Tag = "ID3"; // Kennung am Anfang eines ID3v2-Tags
const id3v1Tag = "TAG"; // Kennung eines ID3v1-Tags
const id3v1TagBytes = 128; // Länge eines ID3v1-Tags
const apeTag = "APETAGEX"; // Kennung in Kopf und Footer eines APE-Tags
const apeHeaderBytes = 32; // Länge von Kopf und Footer eines APE-Tags
const apeVersions = [1000, 2000]; // Versionen von APEv1 und APEv2
const apeHasHeaderFlag = 0x80000000; // Flag-Bit: das Tag hat einen Kopf
const apeIsHeaderFlag = 0x20000000; // Flag-Bit: dieser Block ist der Kopf, nicht der Footer
const maximumTagPaddingBytes = 4096; // Nullbytes hinter der angegebenen Tag-Größe, die noch zum Tag zählen (Padding, das der Tagger nicht mitgezählt hat)
const frameHeaderKeyCount = 1024; // Anzahl der Bitmuster aus Versionsbits, drittem Kopf-Byte ohne Private-Bit und Mono-Bit
const frameHeaders = buildFrameHeaders(); // Frame-Kopf je Bitmuster, einmal berechnet, null bei ungültigem Kopf

export function scanMp3Bitrates(bytes) {
  const tagsEnd = skipId3v2Tags(bytes);
  const searchEnd = Math.min(bytes.length, tagsEnd + maximumSyncSearchBytes);
  const firstPosition = findChainedFrame(bytes, tagsEnd, searchEnd, null);
  if (firstPosition === -1) return null;
  const firstHeader = readFrameHeader(bytes, firstPosition);
  const hasBitrateHeader = isBitrateHeaderFrame(bytes, firstPosition, firstHeader);
  let position = hasBitrateHeader ? firstPosition + firstHeader.frameBytes : firstPosition;
  const frameCountsByBitrate = new Map();
  let irregularityCount = 0;
  while (position < bytes.length && irregularityCount <= maximumIrregularities) {
    const header = readFrameHeader(bytes, position);
    const isStreamHeader = header !== null && belongsToStream(header, firstHeader);
    if (isStreamHeader && position + header.frameBytes <= bytes.length) {
      const bitrate = header.kilobitsPerSecond;
      frameCountsByBitrate.set(bitrate, (frameCountsByBitrate.get(bitrate) ?? 0) + 1);
      position += header.frameBytes;
    } else if (header !== null && isFollowedByFrame(bytes, position, header)) {
      irregularityCount++;
      position += header.frameBytes;
    } else {
      const nextPosition = findChainedFrame(bytes, position + 1, bytes.length, null);
      const isTruncatedLastFrame = isStreamHeader && nextPosition === -1;
      let gapEnd = nextPosition === -1 ? bytes.length : nextPosition;
      const knownTag = findKnownTag(bytes, position, gapEnd);
      if (knownTag !== null && knownTag.start === position) {
        irregularityCount++;
        position = knownTag.end;
        continue;
      }
      if (knownTag !== null) gapEnd = knownTag.start;
      irregularityCount += countFrameHeaders(bytes, isTruncatedLastFrame ? position + 1 : position, gapEnd);
      if (gapEnd === bytes.length) break;
      if (!isTruncatedLastFrame) irregularityCount++;
      position = gapEnd;
    }
  }
  if (irregularityCount > maximumIrregularities || frameCountsByBitrate.size === 0) return null;
  const bitrates = [...frameCountsByBitrate.keys()].sort((first, second) => first - second);
  return {
    frameCount: [...frameCountsByBitrate.values()].reduce((total, count) => total + count, 0),
    bitrates,
    hasBitrateHeader,
    isVariableBitrate: bitrates.length > 1,
  };
}

function skipId3v2Tags(bytes) {
  let position = 0;
  let tagEnd = readId3v2TagEnd(bytes, position);
  while (tagEnd !== -1) {
    position = tagEnd;
    tagEnd = readId3v2TagEnd(bytes, position);
  }
  return position;
}

function readId3v2TagEnd(bytes, position) {
  if (!hasTagAt(bytes, position, id3v2Tag) || position + id3v2HeaderBytes > bytes.length) {
    return -1;
  }
  const sizeBytes = bytes.subarray(position + 6, position + id3v2HeaderBytes);
  if (sizeBytes.some((sizeByte) => (sizeByte & 0x80) !== 0)) return -1;
  const tagBytes =
    (sizeBytes[0] << 21) | (sizeBytes[1] << 14) | (sizeBytes[2] << 7) | sizeBytes[3];
  const hasFooter = (bytes[position + 5] & id3v2FooterFlag) !== 0;
  return position + id3v2HeaderBytes + tagBytes + (hasFooter ? id3v2HeaderBytes : 0);
}

/** Prüft, ob an [position] die ASCII-Kennung [tag] steht */
function hasTagAt(bytes, position, tag) {
  return String.fromCharCode(...bytes.subarray(position, position + tag.length)) === tag;
}

function findChainedFrame(bytes, start, end, streamHeader) {
  let position = findSyncByte(bytes, start, end);
  while (position !== -1) {
    const header = readFrameHeader(bytes, position);
    if (header !== null && (streamHeader === null || belongsToStream(header, streamHeader))) {
      const nextPosition = position + header.frameBytes;
      const nextHeader = readFrameHeader(bytes, nextPosition);
      if (
        nextPosition === bytes.length ||
        (nextHeader !== null && belongsToStream(nextHeader, header))
      ) {
        return position;
      }
    }
    position = findSyncByte(bytes, position + 1, end);
  }
  return -1;
}

/** Gibt die Position des nächsten Sync-Bytes zwischen [start] und [end] zurück, -1 ohne */
function findSyncByte(bytes, start, end) {
  const position = start < end ? bytes.indexOf(syncByte, start) : -1;
  return position < end ? position : -1;
}

function readFrameHeader(bytes, position) {
  if (position + frameHeaderBytes > bytes.length) return null;
  const secondByte = bytes[position + 1];
  const layer = (secondByte >> 1) & 0b11;
  if (bytes[position] !== syncByte || (secondByte & 0xe0) !== 0xe0 || layer !== layer3) return null;
  const version = (secondByte >> 3) & 0b11;
  const monoBit = (bytes[position + 3] >> 6) === monoChannelMode ? 1 : 0;
  return frameHeaders[(version << 8) | (bytes[position + 2] & 0xfe) | monoBit];
}

/** Prüft, ob [header] dieselbe MPEG-Version und Abtastrate wie [streamHeader] hat */
function belongsToStream(header, streamHeader) {
  return header.version === streamHeader.version && header.sampleRate === streamHeader.sampleRate;
}

function isBitrateHeaderFrame(bytes, position, header) {
  const sideInformationBytes =
    header.version === mpeg1Version ? mpeg1SideInformationBytes : mpeg2SideInformationBytes;
  const xingPosition =
    position +
    frameHeaderBytes +
    (header.isMono ? sideInformationBytes.mono : sideInformationBytes.stereo);
  return (
    xingTags.some((tag) => hasTagAt(bytes, xingPosition, tag)) ||
    hasTagAt(bytes, position + vbriOffset, vbriTag)
  );
}

/** Prüft, ob hinter dem Frame an [position] ein gültiger Frame-Kopf oder das Dateiende steht */
function isFollowedByFrame(bytes, position, header) {
  const nextPosition = position + header.frameBytes;
  return nextPosition === bytes.length || readFrameHeader(bytes, nextPosition) !== null;
}

/** Gibt das vertrauenswürdige ID3v2- oder APE-Tag zurück, das als erstes zwischen [start] und [end] beginnt */
function findKnownTag(bytes, start, end) {
  const knownTags = [findId3v2Tag(bytes, start, end), findApeTag(bytes, start, end)].filter((tag) => tag !== null);
  return knownTags.reduce((first, tag) => (first === null || tag.start < first.start ? tag : first), null);
}

function findId3v2Tag(bytes, start, end) {
  let position = findAscii(bytes, id3v2Tag, start, end);
  while (position !== -1) {
    const tagEnd = findTrustedTagEnd(bytes, readId3v2TagEnd(bytes, position));
    if (tagEnd !== -1) return { start: position, end: tagEnd };
    position = findAscii(bytes, id3v2Tag, position + 1, end);
  }
  return null;
}

function findTrustedTagEnd(bytes, tagEnd) {
  if (tagEnd < 0 || tagEnd > bytes.length) return -1;
  const paddingEnd = Math.min(bytes.length, tagEnd + maximumTagPaddingBytes);
  let landingPosition = tagEnd;
  while (landingPosition < paddingEnd && bytes[landingPosition] === 0) landingPosition++;
  const isTrusted =
    landingPosition === bytes.length ||
    readFrameHeader(bytes, landingPosition) !== null ||
    readId3v2TagEnd(bytes, landingPosition) !== -1 ||
    hasTagAt(bytes, landingPosition, apeTag) ||
    (landingPosition + id3v1TagBytes === bytes.length && hasTagAt(bytes, landingPosition, id3v1Tag));
  return isTrusted ? landingPosition : -1;
}

function findAscii(bytes, text, start, end) {
  const lastStart = end - text.length;
  let position = start <= lastStart ? bytes.indexOf(text.charCodeAt(0), start) : -1;
  while (position !== -1 && position <= lastStart) {
    if (bytes[position + 1] === text.charCodeAt(1) && hasTagAt(bytes, position, text)) return position;
    position = bytes.indexOf(text.charCodeAt(0), position + 1);
  }
  return -1;
}

function findApeTag(bytes, start, end) {
  let position = findAscii(bytes, apeTag, start, end);
  while (position !== -1) {
    const tag = readApeTag(bytes, position);
    if (tag !== null && tag.start >= start && tag.start < end) {
      const tagEnd = findTrustedTagEnd(bytes, tag.end);
      if (tagEnd !== -1) return { start: tag.start, end: tagEnd };
    }
    position = findAscii(bytes, apeTag, position + 1, end);
  }
  return null;
}

function readApeTag(bytes, position) {
  if (position + apeHeaderBytes > bytes.length || !hasTagAt(bytes, position, apeTag)) return null;
  const version = readUint32LittleEndian(bytes, position + 8);
  const tagBytes = readUint32LittleEndian(bytes, position + 12);
  const flags = readUint32LittleEndian(bytes, position + 20);
  if (!apeVersions.includes(version) || tagBytes < apeHeaderBytes) return null;
  if ((flags & apeIsHeaderFlag) !== 0) {
    return { start: position, end: position + apeHeaderBytes + tagBytes };
  }
  const hasHeader = (flags & apeHasHeaderFlag) !== 0;
  const tagEnd = position + apeHeaderBytes;
  const tagStart = tagEnd - tagBytes - (hasHeader ? apeHeaderBytes : 0);
  if (tagStart < 0 || (hasHeader && !hasTagAt(bytes, tagStart, apeTag))) return null;
  return { start: tagStart, end: tagEnd };
}

/** Liest die vorzeichenlose 32-Bit-Zahl in Little Endian an [position] */
function readUint32LittleEndian(bytes, position) {
  return (bytes[position] | (bytes[position + 1] << 8) | (bytes[position + 2] << 16) | (bytes[position + 3] << 24)) >>> 0;
}

function countFrameHeaders(bytes, start, end) {
  let count = 0;
  let position = findSyncByte(bytes, start, end);
  while (position !== -1) {
    if (isCountableFrameHeader(bytes, position)) count++;
    position = findSyncByte(bytes, position + 1, end);
  }
  return count;
}

function isCountableFrameHeader(bytes, position) {
  if (!isMpegAudioHeader(bytes, position)) return false;
  if (((bytes[position + 1] >> 1) & 0b11) === layer3 || bytes[position + 2] >> 4 === freeBitrateIndex) {
    return true;
  }
  const nextPosition = position + computeOtherLayerFrameBytes(bytes, position);
  return nextPosition === bytes.length || isMpegAudioHeader(bytes, nextPosition);
}

function isMpegAudioHeader(bytes, position) {
  if (position + frameHeaderBytes > bytes.length || bytes[position] !== syncByte) return false;
  const secondByte = bytes[position + 1];
  const thirdByte = bytes[position + 2];
  const version = (secondByte >> 3) & 0b11;
  const layer = (secondByte >> 1) & 0b11;
  if ((secondByte & 0xe0) !== 0xe0 || version === reservedVersion || layer === reservedLayer) {
    return false;
  }
  return thirdByte >> 4 !== badBitrateIndex && ((thirdByte >> 2) & 0b11) !== reservedSampleRateIndex;
}

function computeOtherLayerFrameBytes(bytes, position) {
  const secondByte = bytes[position + 1];
  const thirdByte = bytes[position + 2];
  const version = (secondByte >> 3) & 0b11;
  const bitrateIndex = thirdByte >> 4;
  const sampleRate = sampleRatesByVersion.get(version)[(thirdByte >> 2) & 0b11];
  const paddingSlots = (thirdByte >> 1) & 1;
  const isLayer1 = ((secondByte >> 1) & 0b11) === layer1;
  const kilobitsPerSecond = (isLayer1 ? layer1BitratesByVersion : layer2BitratesByVersion).get(version)[bitrateIndex];
  if (isLayer1) {
    const slots = Math.floor(Math.floor(((layer1SamplesPerFrame / 8) * kilobitsPerSecond * 1000) / sampleRate) / layer1SlotBytes);
    return (slots + paddingSlots) * layer1SlotBytes;
  }
  return Math.floor(((layer2SamplesPerFrame / 8) * kilobitsPerSecond * 1000) / sampleRate) + paddingSlots;
}

function buildFrameHeaders() {
  const headers = [];
  for (let key = 0; key < frameHeaderKeyCount; key++) {
    headers.push(decodeFrameHeader(key >> 8, key & 0xfe, (key & 1) === 1));
  }
  return headers;
}

function decodeFrameHeader(version, thirdByte, isMono) {
  const bitrates = bitratesByVersion.get(version);
  const bitrateIndex = thirdByte >> 4;
  const sampleRateIndex = (thirdByte >> 2) & 0b11;
  if (
    bitrates === undefined ||
    bitrateIndex === freeBitrateIndex ||
    bitrateIndex === badBitrateIndex ||
    sampleRateIndex === reservedSampleRateIndex
  ) {
    return null;
  }
  const kilobitsPerSecond = bitrates[bitrateIndex];
  const sampleRate = sampleRatesByVersion.get(version)[sampleRateIndex];
  const samplesPerFrame = version === mpeg1Version ? mpeg1SamplesPerFrame : mpeg2SamplesPerFrame;
  const paddingBytes = (thirdByte >> 1) & 1;
  return {
    version,
    kilobitsPerSecond,
    sampleRate,
    isMono,
    frameBytes:
      Math.floor(((samplesPerFrame / 8) * kilobitsPerSecond * 1000) / sampleRate) + paddingBytes,
  };
}
