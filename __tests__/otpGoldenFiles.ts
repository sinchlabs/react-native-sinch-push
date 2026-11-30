// Loads the OTP goldens `npm run proto:fetch` copies out of the pinned
// sinch-push-relay commit into the gitignored `proto-testdata/otp/`.

import * as fs from 'fs';
import * as path from 'path';

const DIR = path.join(__dirname, '..', 'proto-testdata', 'otp');

function load<T>(name: string): T {
  const file = path.join(DIR, name);
  if (!fs.existsSync(file)) {
    throw new Error(`${file} is missing: run \`npm run proto:fetch\` (goldenVectors in proto-sources.json)`);
  }
  return JSON.parse(fs.readFileSync(file, 'utf8')) as T;
}

export interface TemplateGolden {
  templateId: string;
  version: number;
  backgroundColor: string;
  title: string;
  subtitle: string;
  imageUrl: string;
  primaryButton: { color: string; text: string; style: 'filled' | 'outlined' | 'text' };
  cancelButton: { color: string; text: string; style: 'filled' | 'outlined' | 'text' };
}

export const templateGolden = (): TemplateGolden => load<TemplateGolden>('template.v1.json');
