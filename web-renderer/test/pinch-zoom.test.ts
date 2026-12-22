import fs from 'fs';
import path from 'path';

describe('pinch-to-zoom ownership', () => {
  const srcDir = path.resolve(__dirname, '../src');
  const allSources = fs.readdirSync(srcDir)
    .filter(name => name.endsWith('.ts'))
    .map(name => ({ name, text: fs.readFileSync(path.join(srcDir, name), 'utf8') }));

  test('no renderer source registers a non-passive wheel listener', () => {
    for (const { name, text } of allSources) {
      expect(text).not.toMatch(/addEventListener\(\s*['"]wheel['"][\s\S]{0,200}?passive\s*:\s*false/);
      void name;
    }
  });

  test('renderer does not forward wheel or gesture events to Swift zoom bridges', () => {
    for (const { text } of allSources) {
      expect(text).not.toContain('messageHandlers?.pinchZoom');
      expect(text).not.toContain('messageHandlers?.gestureZoom');
    }
  });

  test('only follow-file registers a passive global wheel listener for follow-pause detection (W14-20)', () => {
    const wheelFiles = allSources
      .filter(({ text }) => /addEventListener\(\s*['"]wheel['"]/.test(text))
      .map(({ name }) => name);
    expect(wheelFiles).toEqual(['follow-file.ts']);
    const followSource = allSources.find(({ name }) => name === 'follow-file.ts')!.text;
    expect(followSource).toMatch(/addEventListener\(\s*['"]wheel['"][\s\S]{0,120}?passive\s*:\s*true/);
  });
});
