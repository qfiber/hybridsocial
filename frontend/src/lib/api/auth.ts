import { api } from './client.js';
import type { AuthTokens, Identity, TwoFactorSetup } from './types.js';

export interface LoginRequest {
  email: string;
  password: string;
  totp_code?: string;
}

export interface RegisterRequest {
  email: string;
  handle: string;
  password: string;
  display_name?: string;
  invite_code?: string;
  locale?: string;
}

export function login(data: LoginRequest): Promise<AuthTokens> {
  return api.post('/api/v1/auth/login', data);
}

export function register(data: RegisterRequest): Promise<AuthTokens> {
  return api.post('/api/v1/auth/register', data);
}

export function refreshTokens(): Promise<AuthTokens> {
  // Refresh token sent via httpOnly cookie automatically
  return api.post('/api/v1/auth/refresh', {});
}

/** `other_accounts`: ids of the accounts still signed in in this browser. */
export function logout(): Promise<{ other_accounts?: string[] }> {
  return api.post('/api/v1/auth/logout');
}

export function switchAccount(id: string): Promise<{ identity_id: string }> {
  return api.post(`/api/v1/auth/accounts/${encodeURIComponent(id)}/switch`);
}

export function forgetAccount(id: string): Promise<void> {
  return api.delete(`/api/v1/auth/accounts/${encodeURIComponent(id)}`);
}

export function getCurrentUser(): Promise<Identity> {
  return api.get('/api/v1/auth/me');
}

export function setupTwoFactor(): Promise<TwoFactorSetup> {
  return api.post('/api/v1/auth/2fa/setup');
}

export function verifyTwoFactor(code: string): Promise<{ success: boolean }> {
  return api.post('/api/v1/auth/2fa/verify', { code });
}

export function disableTwoFactor(code: string): Promise<void> {
  return api.delete('/api/v1/auth/2fa', { code });
}

export function requestPasswordReset(email: string): Promise<void> {
  return api.post('/api/v1/auth/password/reset', { email });
}

export function confirmPasswordReset(
  token: string,
  password: string,
  passwordConfirmation: string,
): Promise<void> {
  return api.post('/api/v1/auth/password/change', {
    token,
    password,
    password_confirmation: passwordConfirmation,
  });
}

export function changePassword(currentPassword: string, newPassword: string): Promise<void> {
  return api.post('/api/v1/auth/password/change', {
    current_password: currentPassword,
    new_password: newPassword
  });
}
