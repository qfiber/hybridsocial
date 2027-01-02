/** A page of the HybridSocial project's own website, which is in Arabic and English. */
export function projectSite(path: 'hosting/' | 'servers/', locale: string): string {
  return `https://hybridsocial.dev/${locale.startsWith('ar') ? 'ar/' : ''}${path}`;
}
