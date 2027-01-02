<script lang="ts">
  import { goto } from '$app/navigation';
  import { onMount } from 'svelte';
  import { api, ApiError } from '$lib/api/client.js';
  import { setUser, currentUser, swapDrafts } from '$lib/stores/auth.js';
  import { getCurrentUser } from '$lib/api/auth.js';
  import Avatar from '$lib/components/ui/Avatar.svelte';
  import { syncPushSubscription } from '$lib/utils/push.js';
  import { tError } from '$lib/utils/i18n.js';
  import { t, locale } from '$lib/stores/i18n.js';
  import { projectSite } from '$lib/utils/project-site.js';
  import { powFields } from '$lib/utils/pow.js';
  import { encodeBase64Url } from '$lib/utils/base64url.js';
  import { instanceName } from '$lib/stores/instance.js';
  import BrandMark from '$lib/components/ui/BrandMark.svelte';
  import Captcha from '$lib/components/auth/Captcha.svelte';

  let email = $state('');
  let password = $state('');
  let showPassword = $state(false);
  let otpCode = $state('');
  let error = $state('');

  // Email-confirmation gate: shown when login returns auth.email_not_confirmed.
  let emailUnconfirmed = $state(false);
  let unconfirmedEmail = $state('');
  let contactEmail = $state('');
  let resending = $state(false);
  let resendMsg = $state('');
  let loading = $state(false);
  let passkeyLoading = $state(false);
  let passkeyMode = $state(false);
  let passkeyEmail = $state('');
  let passkeyStep = $state<'email' | 'key'>('email');
  let passkeyError = $state('');
  let otpRequired = $state(false);
  let otpToken = $state('');
  let keyAccepted = $state(false);
  let otpCountdown = $state(60);
  let otpExpired = $state(false);

  // Anti-abuse gates on the credential step (blunts credential stuffing /
  // brute force). Not applied to the 2FA step — that first login already
  // passed them.
  let captchaProvider = $state('none');
  let captchaSiteKey = $state('');
  let captchaToken = $state('');
  let captcha: { getToken: () => Promise<string>; reset: () => void } | undefined = $state();
  let captchaWidget = $derived(
    captchaProvider === 'turnstile' || captchaProvider === 'hcaptcha'
  );

  // Where to land after a successful login. Set by flows that interrupt the
  // user mid-task — currently the OAuth consent screen at /authorize.
  let nextPath = $state('/home');

  // Only same-origin paths: an absolute URL (or a protocol-relative "//host")
  // would turn login into an open redirect.
  function safeNext(value: string | null): string {
    if (!value) return '/home';
    if (!value.startsWith('/') || value.startsWith('//') || value.startsWith('/\\')) return '/home';
    return value;
  }

  onMount(() => {
    // Pre-fill the identifier when arriving from the account switcher's
    // "switch to @handle" / "add account" links (?handle=...).
    try {
      const params = new URL(window.location.href).searchParams;
      const h = params.get('handle');
      if (h) email = h;
      nextPath = safeNext(params.get('next'));
    } catch {
      /* ignore */
    }
    checkCaptcha();
  });

  async function checkCaptcha() {
    try {
      const info = await api.get<{
        captcha_provider?: string;
        captcha_site_key?: string;
        contact_email?: string;
      }>('/api/v1/instance/info');
      if (info.captcha_provider && info.captcha_provider !== 'none' && info.captcha_site_key) {
        captchaProvider = info.captcha_provider;
        captchaSiteKey = info.captcha_site_key;
      }
      contactEmail = info.contact_email || '';
    } catch {
      /* treat as disabled */
    }
  }
  let countdownInterval: ReturnType<typeof setInterval> | null = null;

  function startCountdown() {
    otpCountdown = 60;
    otpExpired = false;
    if (countdownInterval) clearInterval(countdownInterval);
    countdownInterval = setInterval(() => {
      otpCountdown -= 1;
      if (otpCountdown <= 0) {
        otpExpired = true;
        if (countdownInterval) clearInterval(countdownInterval);
      }
    }, 1000);
  }

  function formatCountdown(seconds: number): string {
    const m = Math.floor(seconds / 60);
    const s = seconds % 60;
    return `${m.toString().padStart(2, '0')}:${s.toString().padStart(2, '0')}`;
  }

  // Signed in: the response set the cookies.
  async function enter() {
    const previous = $currentUser;
    try {
      const user = await getCurrentUser();
      setUser(user);
      if (previous) swapDrafts(previous.id, user.id);
    } catch {}
    if (previous) {
      // Another account was open: a full load clears what the stores hold of it.
      window.location.href = nextPath;
      return;
    }
    syncPushSubscription();
    await goto(nextPath);
  }

  async function handleSubmit(e: SubmitEvent) {
    e.preventDefault();
    error = '';
    loading = true;

    try {
      if (otpRequired && otpCode) {
        const result = await api.post<{
          access_token?: string;
          refresh_token?: string;
          expires_in?: number;
          identity_id?: string;
        }>('/api/v1/auth/2fa/login', {
          otp_token: otpToken,
          code: otpCode
        });

        if (result.access_token) {
          if (countdownInterval) clearInterval(countdownInterval);
          await enter();
        }
      } else {
        const body: Record<string, unknown> = { email, password, ...(await powFields()) };
        if (captchaProvider !== 'none' && captcha) {
          body.captcha_token = await captcha.getToken();
        }

        const result = await api.post<{
          access_token?: string;
          refresh_token?: string;
          otp_required?: boolean;
          methods?: ('totp' | 'security_key')[];
          otp_token?: string;
          expires_in?: number;
        }>('/api/v1/auth/login', body);

        if (result.otp_required) {
          keyAccepted = result.methods?.includes('security_key') ?? false;
          if (keyAccepted && !result.methods?.includes('totp')) {
            openPasskeyMode();
            await passkeyNext();
            return;
          }
          otpRequired = true;
          otpToken = result.otp_token || '';
          startCountdown();
          loading = false;
          return;
        }

        if (result.access_token) {
          await enter();
        }
      }
    } catch (err) {
      if (err instanceof ApiError && err.body.error === 'auth.email_not_confirmed') {
        // Swap to the confirm-your-email gate instead of a bare error.
        unconfirmedEmail = email;
        resendMsg = '';
        emailUnconfirmed = true;
      } else if (err instanceof ApiError) {
        error = tError(err.body.error);
      } else {
        error = tError('unknown');
      }
      // Captcha tokens are single-use; refresh so a retry (e.g. after a wrong
      // password) isn't rejected.
      if (!otpRequired) captcha?.reset();
    } finally {
      loading = false;
    }
  }

  async function resendConfirmation() {
    if (resending || !unconfirmedEmail) return;
    resending = true;
    resendMsg = '';
    try {
      await api.post('/api/v1/auth/resend_confirmation', { email: unconfirmedEmail });
      resendMsg = $t('login.resend_sent');
    } catch (err) {
      if (err instanceof ApiError && err.status === 429) {
        resendMsg = $t('login.resend_limit');
      } else {
        resendMsg = $t('login.resend_failed');
      }
    } finally {
      resending = false;
    }
  }

  function openPasskeyMode() {
    passkeyMode = true;
    passkeyStep = 'email';
    passkeyEmail = email.trim();  // pre-fill from main form if they typed it
    passkeyError = '';
  }

  function closePasskeyMode() {
    passkeyMode = false;
    passkeyStep = 'email';
    passkeyError = '';
  }

  async function passkeyNext() {
    if (!passkeyEmail.trim()) {
      passkeyError = $t('login.key_email_missing');
      return;
    }
    passkeyStep = 'key';
    passkeyError = '';
    await loginWithPasskey();
  }

  async function loginWithPasskey() {
    if (!navigator.credentials) {
      passkeyError = $t('login.key_unsupported');
      return;
    }

    passkeyLoading = true;
    passkeyError = '';
    try {
      const options = await api.post<any>('/api/v1/auth/webauthn/login/challenge', { email: passkeyEmail.trim() });

      // 2. Ask browser to authenticate with the key
      const publicKey = {
        challenge: Uint8Array.from(atob(options.challenge.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0)),
        rpId: options.rpId,
        timeout: options.timeout,
        userVerification: (options.userVerification || 'preferred') as UserVerificationRequirement,
        allowCredentials: options.allowCredentials.map((c: any) => ({
          type: c.type as 'public-key',
          id: Uint8Array.from(atob(c.id.replace(/-/g, '+').replace(/_/g, '/')), ch => ch.charCodeAt(0)),
        })),
      };

      const assertion = await navigator.credentials.get({ publicKey }) as PublicKeyCredential;
      if (!assertion) throw new Error('No assertion returned');

      const response = assertion.response as AuthenticatorAssertionResponse;

      // 3. Verify with server and get tokens
      const result = await api.post<any>('/api/v1/auth/webauthn/login/verify', {
        email: passkeyEmail.trim(),
        credential_id: encodeBase64Url(assertion.rawId),
        client_data_json: encodeBase64Url(response.clientDataJSON),
        authenticator_data: encodeBase64Url(response.authenticatorData),
        signature: encodeBase64Url(response.signature),
      });

      if (result.access_token) {
        await enter();
      }
    } catch (e) {
      passkeyStep = 'email';
      if (e instanceof Error && e.name === 'NotAllowedError') {
        passkeyError = $t('login.key_cancelled');
      } else {
        passkeyError = $t('login.key_failed');
      }
    } finally {
      passkeyLoading = false;
    }
  }

  function resetOtp() {
    otpRequired = false;
    otpCode = '';
    otpToken = '';
    otpExpired = false;
    error = '';
    if (countdownInterval) clearInterval(countdownInterval);
  }

  function handleKeydown(e: KeyboardEvent) {
    if (e.key === 'Enter') {
      const form = (e.target as HTMLElement).closest('form');
      if (form) form.requestSubmit();
    }
  }
</script>

<svelte:head>
  <title>{$t('login.submit')} - {$instanceName}</title>
</svelte:head>

<div class="auth-card">
  <div class="auth-logo">
    <BrandMark size={40} />
  </div>

  {#if emailUnconfirmed}
    {@const sentTo = $t('login.confirm_sent').split('{email}')}
    {@const support = $t('login.support_email').split('{email}')}
    <h1 class="auth-title">{$t('login.confirm_title')}</h1>
    <p class="auth-subtitle">
      {$t('login.confirm_hint', { instance: $instanceName })}
    </p>
    <p class="auth-gate-text">
      {sentTo[0]}<strong><bdi>{unconfirmedEmail}</bdi></strong>{sentTo[1]}
    </p>

    {#if resendMsg}
      <div class="auth-gate-note" role="status">{resendMsg}</div>
    {/if}

    <button
      type="button"
      class="auth-submit"
      disabled={resending}
      onclick={resendConfirmation}
    >
      {resending ? $t('login.resending') : $t('login.resend')}
    </button>

    <p class="auth-gate-support">
      {#if contactEmail}
        {support[0]}<a href="mailto:{contactEmail}"><bdi>{contactEmail}</bdi></a>{support[1]}
      {:else}
        {$t('login.support_admin')}
      {/if}
    </p>

    <button
      type="button"
      class="auth-back-btn"
      onclick={() => { emailUnconfirmed = false; resendMsg = ''; }}
    >
      {$t('login.back')}
    </button>
  {:else}
  <h1 class="auth-title">{$t('login.title')}</h1>
  <p class="auth-subtitle">{$t('login.subtitle')}</p>

  {#if $currentUser}
    <!-- Reaching /login (e.g. via "Add another account") does NOT log the
         current account out — the session is still live. Make that visible
         and give a one-tap way back so bailing out doesn't feel like a
         logout. Signing in below simply switches to the new account. -->
    <div class="active-session" role="note">
      <Avatar
        src={$currentUser.avatar_url}
        name={$currentUser.display_name || $currentUser.handle}
        size="sm"
      />
      <div class="active-session-text">
        <span class="active-session-label">{$t('login.still_signed_in')}</span>
        <span class="active-session-handle"><bdi>@{$currentUser.handle}</bdi></span>
      </div>
      <button type="button" class="active-session-back" onclick={() => goto('/home')}>
        {$t('login.back_to_app')}
      </button>
    </div>
  {/if}

  {#if error}
    <div class="auth-error" role="alert">
      <span class="auth-error-icon" aria-hidden="true">!</span>
      {error}
    </div>
  {/if}

  <form onsubmit={handleSubmit} novalidate>
    {#if !otpRequired}
      <div class="auth-field">
        <label class="auth-label" for="email">{$t('login.identifier')}</label>
        <input
          id="email"
          type="text"
          class="auth-input"
          placeholder={$t('login.identifier')}
          bind:value={email}
          required
          disabled={loading}
          autocomplete="username"
        />
      </div>

      <div class="auth-field">
        <label class="auth-label" for="password">{$t('auth.password')}</label>
        <div class="auth-input-wrap">
          <input
            id="password"
            type={showPassword ? 'text' : 'password'}
            class="auth-input auth-input-password"
            placeholder={$t('auth.password')}
            bind:value={password}
            required
            disabled={loading}
            autocomplete="current-password"
            onkeydown={handleKeydown}
          />
          <button
            type="button"
            class="auth-password-toggle"
            onclick={() => showPassword = !showPassword}
            tabindex={-1}
            aria-label={showPassword ? $t('login.hide_password') : $t('login.show_password')}
          >
            {#if showPassword}
              <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94" />
                <path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19" />
                <line x1="1" y1="1" x2="23" y2="23" />
              </svg>
            {:else}
              <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                <path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z" />
                <circle cx="12" cy="12" r="3" />
              </svg>
            {/if}
          </button>
        </div>
        <div class="auth-field-footer">
          <a href="/reset-password" class="auth-link">{$t('auth.forgot_password')}</a>
          <span class="auth-sep"> · </span>
          <a href="/recover" class="auth-link">{$t('login.lost_email')}</a>
        </div>
      </div>

      {#if captchaProvider !== 'none' && captchaSiteKey}
        <div class="auth-field">
          <Captcha
            bind:this={captcha}
            provider={captchaProvider}
            siteKey={captchaSiteKey}
            bind:token={captchaToken}
            action="login"
          />
        </div>
      {/if}
    {:else}
      {#if otpExpired}
        <div class="auth-otp-expired">
          <p class="auth-otp-expired-text">{$t('login.code_expired')}</p>
        </div>
      {:else}
        <div class="auth-field">
          <div class="auth-otp-header">
            <label for="otp" class="auth-label">{$t('auth.2fa_code')}</label>
            <span class="auth-otp-timer" class:auth-otp-timer-warning={otpCountdown <= 10}>
              {formatCountdown(otpCountdown)}
            </span>
          </div>
          <p class="auth-hint">{$t('login.code_hint')}</p>
          <input
            id="otp"
            type="text"
            inputmode="numeric"
            pattern="[0-9]*"
            maxlength={6}
            class="auth-input auth-otp-input"
            placeholder="000000"
            bind:value={otpCode}
            required
            disabled={loading}
            autocomplete="one-time-code"
            onkeydown={handleKeydown}
          />
        </div>
      {/if}
    {/if}

    {#if otpExpired}
      <button type="button" class="auth-submit" onclick={resetOtp}>
        {$t('common.retry')}
      </button>
    {:else}
      <button
        type="submit"
        class="auth-submit"
        disabled={loading ||
          (otpRequired && otpExpired) ||
          (!otpRequired && captchaWidget && !captchaToken)}
      >
        {#if loading}
          <span class="auth-spinner" aria-hidden="true"></span>
          {$t('login.signing_in')}
        {:else if otpRequired}
          {$t('login.verify')}
        {:else}
          {$t('login.submit')}
        {/if}
      </button>
    {/if}
  </form>

  {#if otpRequired && keyAccepted}
    <button type="button" class="auth-passkey-btn" onclick={() => { openPasskeyMode(); passkeyNext(); }}>
      <span class="material-symbols-outlined" style="font-size: 20px">key</span>
      {$t('login.key_title')}
    </button>
  {/if}

  {#if otpRequired && !otpExpired}
    <button
      type="button"
      class="auth-back-btn"
      onclick={resetOtp}
    >
      {$t('login.back')}
    </button>
  {/if}

  {#if !otpRequired}
    <div class="auth-divider">
      <span>{$t('login.or')}</span>
    </div>

    <button type="button" class="auth-passkey-btn" onclick={openPasskeyMode}>
      <span class="material-symbols-outlined" style="font-size: 20px">key</span>
      {$t('login.key_title')}
    </button>

    <a href="/register" class="auth-alt-btn">{$t('auth.register')}</a>
  {/if}
  {/if}
</div>

<!-- Security Key Login Modal -->
{#if passkeyMode}
  <div class="passkey-overlay" onclick={closePasskeyMode} role="presentation">
    <div class="passkey-modal" onclick={(e) => e.stopPropagation()}>
      <button type="button" class="passkey-close" onclick={closePasskeyMode} aria-label={$t('common.close')}>
        <span class="material-symbols-outlined">close</span>
      </button>

      <div class="passkey-icon-wrap">
        <span class="material-symbols-outlined passkey-icon">key</span>
      </div>

      {#if passkeyStep === 'email'}
        <h2 class="passkey-title">{$t('login.key_title')}</h2>
        <p class="passkey-desc">{$t('login.key_hint')}</p>

        {#if passkeyError}
          <div class="passkey-error">{passkeyError}</div>
        {/if}

        <form onsubmit={(e) => { e.preventDefault(); passkeyNext(); }}>
          <input
            type="text"
            autocomplete="username"
            class="passkey-input"
            placeholder={$t('login.identifier')}
            bind:value={passkeyEmail}
            autofocus
          />
          <button type="submit" class="passkey-next-btn" disabled={!passkeyEmail.trim()}>
            {$t('common.next')}
          </button>
        </form>
      {:else}
        <h2 class="passkey-title">{$t('login.key_touch')}</h2>
        <p class="passkey-desc">
          {#if passkeyLoading}
            {$t('login.key_waiting')}
          {:else}
            {$t('login.key_ready')}
          {/if}
        </p>

        {#if passkeyLoading}
          <div class="passkey-waiting">
            <div class="passkey-pulse"></div>
          </div>
        {/if}

        <button type="button" class="passkey-back" onclick={() => { passkeyStep = 'email'; passkeyError = ''; }}>
          <span class="material-symbols-outlined rtl-mirror" style="font-size: 16px">arrow_back</span>
          {$t('login.key_other_email')}
        </button>
      {/if}
    </div>
  </div>
{/if}

{#if !otpRequired}
  <div class="auth-info-card">
    <h3 class="auth-info-title">{$t('login.new_here', { instance: $instanceName })}</h3>
    <p class="auth-info-desc">
      {$t('login.new_here_hint')}
    </p>
    <a href={projectSite('hosting/', $locale)} class="auth-info-link">{$t('login.create_server')} <span class="rtl-mirror auth-arrow" aria-hidden="true">&rarr;</span></a>
    <a href={projectSite('servers/', $locale)} class="auth-info-link">{$t('login.explore_servers')} <span class="rtl-mirror auth-arrow" aria-hidden="true">&rarr;</span></a>
  </div>
{/if}

<style>
  /* ---- Card ---- */
  .auth-card {
    background: var(--color-surface-container-lowest);
    border-radius: 14px;
    padding: 32px;
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.04), 0 4px 24px rgba(0, 0, 0, 0.06);
  }

  .auth-logo {
    display: flex;
    justify-content: center;
    margin-block-end: 24px;
  }

  .auth-title {
    font-family: var(--font-sans);
    font-size: 1.25rem;
    font-weight: 700;
    color: var(--color-text);
    text-align: center;
    margin-block-end: 4px;
  }

  .auth-subtitle {
    font-size: 0.875rem;
    color: var(--color-text-secondary);
    text-align: center;
    margin-block-end: 24px;
  }

  /* ---- Still-signed-in banner ---- */
  .active-session {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 10px 12px;
    margin-block-end: 20px;
    border: 1px solid var(--color-border);
    border-radius: var(--radius-lg, 12px);
    background: var(--color-surface-2, rgba(127, 127, 127, 0.08));
  }

  .active-session-text {
    display: flex;
    flex-direction: column;
    min-width: 0;
    line-height: 1.2;
  }

  .active-session-label {
    font-size: 0.75rem;
    color: var(--color-text-secondary);
  }

  .active-session-handle {
    font-size: 0.875rem;
    font-weight: 600;
    color: var(--color-text);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .active-session-back {
    margin-inline-start: auto;
    flex-shrink: 0;
    padding: 6px 12px;
    border: 1px solid var(--color-border);
    border-radius: var(--radius-full, 999px);
    background: transparent;
    color: var(--color-text);
    font-size: 0.8125rem;
    font-weight: 500;
    cursor: pointer;
    transition: background 150ms ease, border-color 150ms ease;
  }

  .active-session-back:hover {
    background: var(--color-surface);
    border-color: var(--color-text-tertiary);
  }

  /* ---- Error ---- */
  .auth-error {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 12px 16px;
    margin-block-end: 16px;
    background: var(--color-danger-soft);
    border-radius: 10px;
    color: var(--color-danger);
    font-size: 0.875rem;
  }

  .auth-error-icon {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 20px;
    height: 20px;
    border-radius: 50%;
    background: var(--color-danger);
    color: white;
    font-size: 0.75rem;
    font-weight: 700;
    flex-shrink: 0;
  }

  /* ---- Fields ---- */
  .auth-field {
    margin-block-end: 16px;
  }

  .auth-label {
    display: block;
    font-size: 0.6875rem;
    font-weight: 700;
    text-transform: uppercase;
    letter-spacing: 0.08em;
    color: var(--color-text-secondary);
    margin-block-end: 6px;
    margin-inline-start: 4px;
  }

  .auth-hint {
    font-size: 0.75rem;
    color: var(--color-text-tertiary);
    margin-block-end: 8px;
    margin-inline-start: 4px;
  }

  .auth-input {
    display: block;
    width: 100%;
    height: 46px;
    padding: 0 16px;
    background: var(--color-surface-container-high);
    border: none;
    border-radius: 10px;
    font-size: 0.875rem;
    color: var(--color-text);
    transition: background-color 0.2s ease, box-shadow 0.2s ease;
  }

  .auth-input::placeholder {
    color: var(--color-text-tertiary);
  }

  .auth-input:focus {
    outline: none;
    background: var(--color-surface-container-lowest);
    box-shadow: 0 0 0 2px rgba(var(--color-primary-rgb), 0.2);
  }

  .auth-input:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }

  .auth-input-wrap {
    position: relative;
  }

  .auth-input-password {
    padding-inline-end: 46px;
  }

  .auth-password-toggle {
    position: absolute;
    inset-inline-end: 0;
    top: 0;
    height: 46px;
    width: 46px;
    display: flex;
    align-items: center;
    justify-content: center;
    background: none;
    border: none;
    color: var(--color-text-tertiary);
    cursor: pointer;
    transition: color 0.15s ease;
  }

  .auth-password-toggle:hover {
    color: var(--color-text-secondary);
  }

  .auth-field-footer {
    display: flex;
    justify-content: flex-end;
    margin-block-start: 8px;
  }

  .auth-link {
    font-size: 0.8125rem;
    color: var(--color-primary);
    text-decoration: none;
    font-weight: 500;
    transition: opacity 0.15s ease;
  }

  .auth-link:hover {
    opacity: 0.8;
  }

  /* ---- OTP ---- */
  .auth-otp-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-block-end: 4px;
  }

  .auth-otp-header .auth-label {
    margin-block-end: 0;
  }

  .auth-otp-timer {
    font-family: var(--font-mono, monospace);
    font-size: 0.8125rem;
    font-weight: 600;
    color: var(--color-text-secondary);
    background: var(--color-surface-container-high);
    padding: 4px 10px;
    border-radius: 8px;
  }

  .auth-otp-timer-warning {
    color: var(--color-danger);
    background: var(--color-danger-soft);
  }

  .auth-otp-expired {
    text-align: center;
    padding: 32px 16px;
  }

  .auth-otp-expired-text {
    color: var(--color-danger);
    font-size: 0.875rem;
    font-weight: 500;
  }

  .auth-otp-input {
    text-align: center;
    letter-spacing: 0.5em;
    font-size: 1.125rem;
    font-weight: 600;
  }

  /* ---- Submit button ---- */
  .auth-submit {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    width: 100%;
    height: 46px;
    margin-block-start: 20px;
    padding: 0 20px;
    background: linear-gradient(135deg, var(--color-primary) 0%, var(--color-primary-hover, var(--color-primary)) 100%);
    color: white;
    border: none;
    border-radius: 9999px;
    font-size: 0.875rem;
    font-weight: 600;
    cursor: pointer;
    box-shadow: 0 4px 14px rgba(var(--color-primary-rgb), 0.25);
    transition: box-shadow 0.15s ease, transform 0.1s ease, opacity 0.15s ease;
  }

  .auth-submit:hover:not(:disabled) {
    box-shadow: 0 6px 20px rgba(var(--color-primary-rgb), 0.35);
  }

  .auth-submit:active:not(:disabled) {
    transform: scale(0.985);
  }

  .auth-submit:disabled {
    opacity: 0.6;
    cursor: not-allowed;
  }

  .auth-back-btn {
    display: block;
    width: 100%;
    margin-block-start: 12px;
    padding: 10px;
    background: transparent;
    border: none;
    border-radius: 9999px;
    color: var(--color-text-secondary);
    font-size: 0.875rem;
    cursor: pointer;
    transition: color 0.15s ease;
  }

  .auth-back-btn:hover {
    color: var(--color-text);
  }

  /* ---- Divider ---- */
  .auth-divider {
    display: flex;
    align-items: center;
    gap: 12px;
    margin: 20px 0;
  }

  .auth-divider::before,
  .auth-divider::after {
    content: '';
    flex: 1;
    height: 1px;
    background: var(--scrim-soft);
  }

  .auth-divider span {
    font-size: 0.8125rem;
    color: var(--color-text-tertiary);
  }

  /* ---- Create account ---- */
  .auth-passkey-btn {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    width: 100%;
    height: 46px;
    margin-block-end: 12px;
    background: var(--color-surface);
    border: 2px solid var(--color-border);
    border-radius: 9999px;
    font-size: 0.875rem;
    font-weight: 600;
    color: var(--color-text);
    cursor: pointer;
    transition: border-color 150ms ease, background 150ms ease;
  }

  .auth-passkey-btn:hover:not(:disabled) {
    border-color: var(--color-primary);
    background: var(--color-primary-soft, rgba(var(--color-primary-rgb), 0.05));
  }

  .auth-passkey-btn:disabled { opacity: 0.5; cursor: not-allowed; }

  /* Passkey modal */
  .passkey-overlay {
    position: fixed; inset: 0;
    background: var(--scrim-medium); backdrop-filter: blur(4px);
    display: flex; align-items: center; justify-content: center;
    z-index: 10000; animation: fade-in 0.15s ease;
  }
  @keyframes fade-in { from { opacity: 0; } to { opacity: 1; } }

  .passkey-modal {
    background: var(--color-surface-container-lowest); border-radius: 20px; padding: 32px;
    max-width: 400px; width: 90%; position: relative;
    box-shadow: 0 20px 60px rgba(0,0,0,0.2);
    animation: modal-in 0.2s cubic-bezier(0.22,1,0.36,1);
    text-align: center;
  }
  @keyframes modal-in { from { opacity: 0; transform: scale(0.95) translateY(8px); } to { opacity: 1; transform: scale(1) translateY(0); } }

  .passkey-close {
    position: absolute; top: 16px; inset-inline-end: 16px;
    background: none; border: none; color: var(--color-text-tertiary); cursor: pointer;
    padding: 4px; border-radius: 50%;
  }
  .passkey-close:hover { color: var(--color-text-secondary); background: var(--color-surface-container); }

  .passkey-icon-wrap { margin-bottom: 16px; }
  .passkey-icon { font-size: 40px; color: var(--color-primary); }

  .passkey-title { font-size: 1.25rem; font-weight: 700; margin-bottom: 6px; }
  .passkey-desc { font-size: 0.875rem; color: var(--color-text-secondary); margin-bottom: 20px; line-height: 1.4; }

  .passkey-error {
    padding: 10px 14px; margin-bottom: 16px;
    background: var(--color-danger-soft); border-radius: 10px; color: var(--color-danger);
    font-size: 0.8125rem;
  }

  .passkey-input {
    display: block; width: 100%; height: 46px;
    padding: 0 16px; background: var(--color-surface-container-high); border: none; border-radius: 10px;
    font-size: 0.875rem; color: var(--color-text); margin-bottom: 12px;
  }
  .passkey-input:focus { outline: none; background: var(--color-surface-container-lowest); box-shadow: 0 0 0 2px rgba(var(--color-primary-rgb),0.2); }

  .passkey-next-btn {
    display: block; width: 100%; height: 46px;
    background: linear-gradient(135deg, var(--color-primary), var(--color-primary-hover, var(--color-primary)));
    color: white; border: none; border-radius: 9999px;
    font-size: 0.875rem; font-weight: 600; cursor: pointer;
  }
  .passkey-next-btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .passkey-next-btn:hover:not(:disabled) { box-shadow: 0 4px 14px rgba(var(--color-primary-rgb),0.25); }

  .passkey-waiting { display: flex; justify-content: center; margin: 20px 0; }
  .passkey-pulse {
    width: 60px; height: 60px; border-radius: 50%;
    background: var(--color-primary-soft, rgba(var(--color-primary-rgb),0.1));
    animation: pulse-ring 1.5s ease-in-out infinite;
  }
  @keyframes pulse-ring {
    0% { transform: scale(0.8); opacity: 0.5; }
    50% { transform: scale(1.2); opacity: 1; }
    100% { transform: scale(0.8); opacity: 0.5; }
  }

  .passkey-back {
    display: inline-flex; align-items: center; gap: 4px;
    background: none; border: none; color: var(--color-text-secondary);
    font-size: 0.8125rem; cursor: pointer; margin-top: 16px;
  }
  .passkey-back:hover { color: var(--color-text-secondary); }

  .auth-alt-btn {
    display: flex;
    align-items: center;
    justify-content: center;
    width: 100%;
    height: 46px;
    border: 1.5px solid var(--scrim-soft);
    border-radius: 9999px;
    font-size: 0.875rem;
    font-weight: 600;
    color: var(--color-primary);
    text-decoration: none;
    transition: background-color 0.15s ease, border-color 0.15s ease;
  }

  .auth-alt-btn:hover {
    background: var(--scrim-tint);
    border-color: var(--color-primary);
  }

  /* ---- Info card ---- */
  .auth-info-card {
    margin-block-start: 16px;
    padding: 20px 24px;
    background: var(--color-surface-container-lowest);
    border-radius: 14px;
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.04), 0 4px 24px rgba(0, 0, 0, 0.06);
  }

  .auth-info-title {
    font-family: var(--font-sans);
    font-size: 0.875rem;
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: 4px;
  }

  .auth-info-desc {
    font-size: 0.75rem;
    color: var(--color-text-secondary);
    line-height: 1.5;
    margin-block-end: 12px;
  }

  .auth-info-link {
    display: block;
    font-size: 0.875rem;
    font-weight: 500;
    color: var(--color-primary);
    text-decoration: none;
    margin-block-end: 4px;
    transition: opacity 0.15s ease;
  }

  .auth-arrow {
    display: inline-block;
  }

  .auth-info-link:hover {
    opacity: 0.8;
  }

  /* ---- Entrance animations ---- */
  @keyframes fadeUp {
    from {
      opacity: 0;
      transform: translateY(16px);
    }
    to {
      opacity: 1;
      transform: translateY(0);
    }
  }

  @keyframes scaleIn {
    from {
      opacity: 0;
      transform: scale(0.92);
    }
    to {
      opacity: 1;
      transform: scale(1);
    }
  }

  .auth-logo {
    animation: scaleIn 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.1s both;
  }

  .auth-title {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.15s both;
  }

  .auth-subtitle {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.2s both;
  }

  .auth-gate-text {
    font-size: 0.9rem;
    line-height: 1.55;
    color: var(--color-text-secondary);
    text-align: center;
    margin: 0 0 20px;
  }

  .auth-gate-note {
    font-size: 0.85rem;
    line-height: 1.5;
    color: var(--color-text);
    background: var(--color-surface-container-low, rgba(0, 0, 0, 0.04));
    border: 1px solid var(--color-border);
    border-radius: 10px;
    padding: 10px 14px;
    margin-bottom: 16px;
    text-align: center;
  }

  .auth-gate-support {
    font-size: 0.8rem;
    line-height: 1.5;
    color: var(--color-text-tertiary);
    text-align: center;
    margin: 18px 0 0;
  }

  .auth-gate-support a {
    color: var(--color-primary);
    text-decoration: none;
  }
  .auth-gate-support a:hover {
    text-decoration: underline;
  }

  .auth-field:nth-child(1) {
    animation: fadeUp 0.45s cubic-bezier(0.22, 1, 0.36, 1) 0.25s both;
  }

  .auth-field:nth-child(2) {
    animation: fadeUp 0.45s cubic-bezier(0.22, 1, 0.36, 1) 0.3s both;
  }

  .auth-submit {
    animation: fadeUp 0.45s cubic-bezier(0.22, 1, 0.36, 1) 0.35s both;
  }

  .auth-divider {
    animation: fadeUp 0.4s cubic-bezier(0.22, 1, 0.36, 1) 0.4s both;
  }

  .auth-alt-btn {
    animation: fadeUp 0.4s cubic-bezier(0.22, 1, 0.36, 1) 0.45s both;
  }

  .auth-info-card {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.5s both;
  }

  /* Interactive effects */
  .auth-card {
    transition: box-shadow 0.3s ease;
  }

  .auth-card:focus-within {
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.04), 0 8px 32px rgba(0, 0, 0, 0.08);
  }

  @media (prefers-reduced-motion: reduce) {
    .auth-logo,
    .auth-title,
    .auth-subtitle,
    .auth-field,
    .auth-submit,
    .auth-divider,
    .auth-alt-btn,
    .auth-info-card {
      animation: none !important;
    }
  }

  /* ---- Spinner ---- */
  .auth-spinner {
    display: inline-block;
    width: 16px;
    height: 16px;
    border: 2px solid currentColor;
    border-inline-end-color: transparent;
    border-radius: 50%;
    animation: spin 0.6s linear infinite;
  }

  @keyframes spin {
    to { transform: rotate(360deg); }
  }
</style>
