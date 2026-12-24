/**
 * Deterministic semantic tag palette tuned for ReaderPod's pure white & pure black
 * monochrome canvas (Light) and deep obsidian canvas (Dark).
 * Keeps UI chrome strictly black & white while giving user tags crisp, refined,
 * scannable pastel tints inspired by Linear, Notion, and Apple Reminders.
 */

export interface TagTone {
  name: string;
  /** Crisp indicator dot color (Light + Dark accessible) */
  dotClass: string;
  /** Soft translucent pill classes for tag chips in lists, cards, and headers */
  tintedClass: string;
}

const TAG_TONES: readonly TagTone[] = [
  {
    name: 'blue',
    dotClass: 'bg-[#2563EB] dark:bg-[#60A5FA]',
    tintedClass:
      'bg-[#2563EB]/[0.09] text-[#1D4ED8] hover:bg-[#2563EB]/[0.15] dark:bg-[#60A5FA]/[0.15] dark:text-[#93C5FD] dark:hover:bg-[#60A5FA]/[0.22]',
  },
  {
    name: 'emerald',
    dotClass: 'bg-[#059669] dark:bg-[#34D399]',
    tintedClass:
      'bg-[#059669]/[0.09] text-[#047857] hover:bg-[#059669]/[0.15] dark:bg-[#34D399]/[0.15] dark:text-[#6EE7B7] dark:hover:bg-[#34D399]/[0.22]',
  },
  {
    name: 'violet',
    dotClass: 'bg-[#7C3AED] dark:bg-[#A78BFA]',
    tintedClass:
      'bg-[#7C3AED]/[0.09] text-[#6D28D9] hover:bg-[#7C3AED]/[0.15] dark:bg-[#A78BFA]/[0.15] dark:text-[#C4B5FD] dark:hover:bg-[#A78BFA]/[0.22]',
  },
  {
    name: 'pink',
    dotClass: 'bg-[#DB2777] dark:bg-[#F472B6]',
    tintedClass:
      'bg-[#DB2777]/[0.085] text-[#BE185D] hover:bg-[#DB2777]/[0.14] dark:bg-[#F472B6]/[0.15] dark:text-[#F9A8D4] dark:hover:bg-[#F472B6]/[0.22]',
  },
  {
    name: 'cyan',
    dotClass: 'bg-[#0891B2] dark:bg-[#22D3EE]',
    tintedClass:
      'bg-[#0891B2]/[0.09] text-[#0E7490] hover:bg-[#0891B2]/[0.15] dark:bg-[#22D3EE]/[0.15] dark:text-[#67E8F9] dark:hover:bg-[#22D3EE]/[0.22]',
  },
  {
    name: 'amber',
    dotClass: 'bg-[#D97706] dark:bg-[#FBBF24]',
    tintedClass:
      'bg-[#D97706]/[0.10] text-[#B45309] hover:bg-[#D97706]/[0.16] dark:bg-[#FBBF24]/[0.15] dark:text-[#FDE68A] dark:hover:bg-[#FBBF24]/[0.22]',
  },
  {
    name: 'indigo',
    dotClass: 'bg-[#4F46E5] dark:bg-[#818CF8]',
    tintedClass:
      'bg-[#4F46E5]/[0.09] text-[#4338CA] hover:bg-[#4F46E5]/[0.15] dark:bg-[#818CF8]/[0.15] dark:text-[#A5B4FC] dark:hover:bg-[#818CF8]/[0.22]',
  },
  {
    name: 'rose',
    dotClass: 'bg-[#E11D48] dark:bg-[#FB7185]',
    tintedClass:
      'bg-[#E11D48]/[0.085] text-[#BE123C] hover:bg-[#E11D48]/[0.14] dark:bg-[#FB7185]/[0.15] dark:text-[#FDA4AF] dark:hover:bg-[#FB7185]/[0.22]',
  },
  {
    name: 'teal',
    dotClass: 'bg-[#0D9488] dark:bg-[#2DD4BF]',
    tintedClass:
      'bg-[#0D9488]/[0.09] text-[#0F766E] hover:bg-[#0D9488]/[0.15] dark:bg-[#2DD4BF]/[0.15] dark:text-[#5EEAD4] dark:hover:bg-[#2DD4BF]/[0.22]',
  },
];

export function normalizeTagName(raw: string): string {
  return raw.trim().replace(/^#+/, '').trim().toLowerCase();
}

export function getTagTone(rawTag: string): TagTone {
  const key = normalizeTagName(rawTag);
  let hash = 131;
  for (let i = 0; i < key.length; i += 1) {
    hash = (Math.imul(hash, 53) + key.charCodeAt(i)) >>> 0;
  }
  return TAG_TONES[hash % TAG_TONES.length];
}
