export interface Mp3BitrateScan {
  frameCount: number; // Musik-Frames ohne Kopf-Frame
  bitrates: number[]; // Vorkommende Bitraten der Musik-Frames in kbit/s, aufsteigend
  hasBitrateHeader: boolean; // Ob vorn ein Xing-, Info- oder VBRI-Kopf steht
  isVariableBitrate: boolean; // Ob die Musik-Frames mehr als eine Bitrate haben (VBR oder ABR)
}

export declare function scanMp3Bitrates(bytes: Uint8Array): Mp3BitrateScan | null;
