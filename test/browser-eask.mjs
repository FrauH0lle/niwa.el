import {execFileSync} from 'node:child_process';
import {join} from 'node:path';

export function easkElpa(root) {
  const version = execFileSync('emacs', ['-Q', '--batch', '--eval',
    '(princ (format "%d.%d" emacs-major-version emacs-minor-version))'], {encoding: 'utf8'});
  return join(root, '.eask', version, 'elpa');
}
