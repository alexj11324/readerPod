import { describe, expect, it } from 'vitest';
import { formatPublishDate, formatPublishYear } from '../lib/format';

describe('Date formatting (UTC stability)', () => {
  it('formats ISO UTC midnight publish dates without shifting backward in negative-UTC timezones', () => {
    expect(formatPublishDate('2022-11-01T00:00:00Z')).toBe('Nov 1, 2022');
    expect(formatPublishDate('2022-01-01T00:00:00Z')).toBe('Jan 1, 2022');
    expect(formatPublishYear('2022-01-01T00:00:00Z')).toBe('2022');
    expect(formatPublishDate(null)).toBeNull();
    expect(formatPublishYear('invalid-date')).toBeNull();
  });
});
