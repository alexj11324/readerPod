import { describe, expect, it } from 'vitest';
import { formatPublishDate, formatPublishYear, getDomainMonogram } from '../lib/format';

describe('Date formatting (UTC stability)', () => {
  it('formats ISO UTC midnight publish dates without shifting backward in negative-UTC timezones', () => {
    expect(formatPublishDate('2022-11-01T00:00:00Z')).toBe('Nov 1, 2022');
    expect(formatPublishDate('2022-01-01T00:00:00Z')).toBe('Jan 1, 2022');
    expect(formatPublishYear('2022-01-01T00:00:00Z')).toBe('2022');
    expect(formatPublishDate(null)).toBeNull();
    expect(formatPublishYear('invalid-date')).toBeNull();
  });
});

describe('getDomainMonogram', () => {
  it('derives the monogram from publisher display label first, falling back to stripped domain', () => {
    expect(getDomainMonogram('news.mongabay.com', 'Mongabay')).toBe('M');
    expect(getDomainMonogram('news.mongabay.com', '  Mongabay  ')).toBe('M');
    expect(getDomainMonogram('getreaderpod.app', 'ReaderPod')).toBe('R');
    expect(getDomainMonogram('sspai.com', '少数派')).toBe('少');
    expect(getDomainMonogram('news.mongabay.com')).toBe('N');
    expect(getDomainMonogram('www.paulgraham.com')).toBe('P');
    expect(getDomainMonogram('example.com', '   ')).toBe('E');
    expect(getDomainMonogram('', '')).toBe('R');
  });
});
