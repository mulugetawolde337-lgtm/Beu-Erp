import 'dotenv/config';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import express, { type NextFunction, type Request, type Response } from 'express';
import { getApp, getApps, initializeApp } from 'firebase-admin/app';
import { getAuth, type DecodedIdToken } from 'firebase-admin/auth';
import { createServer as createViteServer } from 'vite';
import {
  canCreateEmployeeAccount,
  canModifyTargetUser,
  getPermissionsForRole,
  SUPER_ADMIN_ROLE,
  VALID_USER_ROLES,
  validateEmailFormat,
} from './src/utils/serverPolicy.ts';
import type { UserRole } from './src/types/erp.ts';

const PORT = Number(process.env.PORT || 3000);
const isProduction = process.env.NODE_ENV === 'production';

const firebaseConfigPath = path.resolve(process.cwd(), 'firebase-applet-config.json');
const firebaseConfig = JSON.parse(fs.readFileSync(firebaseConfigPath, 'utf-8')) as {
  projectId: string;
};

const adminApp = getApps().length
  ? getApp()
  : initializeApp({ projectId: firebaseConfig.projectId });
const adminAuth = getAuth(adminApp);

const ADMIN_BOOTSTRAP_SECRET = (process.env.ADMIN_BOOTSTRAP_SECRET || '').trim();
const SIGNING_KEY =
  process.env.SESSION_SIGNING_KEY?.trim() || crypto.randomBytes(32).toString('hex');

interface AuthenticatedRequest extends Request {
  firebaseUser?: DecodedIdToken;
}

function timingSafeMatch(provided: string, expected: string): boolean {
  const a = Buffer.from(provided);
  const b = Buffer.from(expected);
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function signAttestation(uid: string, email: string, role: string): string {
  const payload = JSON.stringify({
    uid,
    email,
    role,
    iat: Date.now(),
  });
  const encoded = Buffer.from(payload).toString('base64url');
  const sig = crypto.createHmac('sha256', SIGNING_KEY).update(encoded).digest('base64url');
  return `${encoded}.${sig}`;
}

async function requireFirebaseBearerToken(
  req: AuthenticatedRequest,
  res: Response,
  next: NextFunction,
): Promise<void> {
  const header = req.headers.authorization;
  if (!header || !header.startsWith('Bearer ')) {
    res.status(401).json({ error: 'Missing Bearer authentication token.' });
    return;
  }
  const token = header.slice('Bearer '.length).trim();
  if (!token) {
    res.status(401).json({ error: 'Empty Bearer authentication token.' });
    return;
  }
  try {
    const decoded = await adminAuth.verifyIdToken(token);
    req.firebaseUser = decoded;
    next();
  } catch {
    res.status(401).json({ error: 'Invalid or expired authentication token.' });
  }
}

function isValidRole(value: unknown): value is UserRole {
  return (
    typeof value === 'string' &&
    VALID_USER_ROLES.includes(value as UserRole)
  );
}

async function startServer() {
  const app = express();
  const httpServer = http.createServer(app);
  app.set('trust proxy', 1);

  // Baseline HTTP security headers (Supabase + Vite compatible)
  app.use((_req, res, next) => {
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Referrer-Policy', 'strict-origin-when-cross-origin');
    res.setHeader(
      'Permissions-Policy',
      'camera=(), microphone=(), geolocation=(), payment=()',
    );
    const frameDirective = isProduction
      ? "frame-ancestors 'self' https://aistudio.google.com https://*.usercontent.goog;"
      : '';
    if (isProduction) {
      res.setHeader('Strict-Transport-Security', 'max-age=31536000; includeSubDomains');
    }
    res.setHeader(
      'Content-Security-Policy',
      [
        "default-src 'self'",
        "script-src 'self' 'unsafe-inline' 'unsafe-eval' https://challenges.cloudflare.com",
        "style-src 'self' 'unsafe-inline'",
        "font-src 'self' data:",
        "img-src 'self' data: blob:",
        "frame-src 'self' https://challenges.cloudflare.com",
        "connect-src 'self' https://*.supabase.co wss://*.supabase.co https://*.googleapis.com https://*.firebaseio.com wss://*.firebaseio.com https://challenges.cloudflare.com",
        frameDirective,
      ]
        .filter(Boolean)
        .join('; '),
    );
    next();
  });

  app.use(express.json({ limit: '64kb' }));

  app.get('/api/health', (_req, res) => {
    res.json({ ok: true, service: 'beu-erp-auth-rbac', backend: 'supabase-phase1' });
  });

  // Server attestation endpoint for initial workspace setup
  app.post(
    '/api/auth/bootstrap-verify',
    requireFirebaseBearerToken,
    (req: AuthenticatedRequest, res: Response) => {
      const decoded = req.firebaseUser!;
      const bootstrapSecret =
        typeof req.body?.bootstrapSecret === 'string' ? req.body.bootstrapSecret.trim() : '';

      if (ADMIN_BOOTSTRAP_SECRET && !timingSafeMatch(bootstrapSecret, ADMIN_BOOTSTRAP_SECRET)) {
        res.status(403).json({
          eligible: false,
          error: 'Invalid server bootstrap secret.',
        });
        return;
      }

      if (!decoded.email || !validateEmailFormat(decoded.email)) {
        res.status(403).json({
          eligible: false,
          error: 'Valid administrator email is required.',
        });
        return;
      }

      const attestation = signAttestation(
        decoded.uid,
        decoded.email,
        SUPER_ADMIN_ROLE,
      );

      res.json({
        eligible: true,
        role: SUPER_ADMIN_ROLE,
        attestation,
      });
    },
  );

  // Server-side RBAC policy check for privileged user & inventory actions
  app.post(
    '/api/rbac/authorize',
    requireFirebaseBearerToken,
    (req: AuthenticatedRequest, res: Response) => {
      const decoded = req.firebaseUser!;
      const action = typeof req.body?.action === 'string' ? req.body.action : '';
      const actorRole = req.body?.actorRole;
      const actorIsActive = req.body?.actorIsActive === true;

      if (!isValidRole(actorRole) || !actorIsActive) {
        res.status(403).json({ authorized: false, error: 'Inactive or invalid role.' });
        return;
      }

      if (action === 'create_employee') {
        const targetEmail = typeof req.body?.targetEmail === 'string' ? req.body.targetEmail : '';
        const targetRole = req.body?.targetRole;

        if (!canCreateEmployeeAccount(actorRole, actorIsActive)) {
          res.status(403).json({
            authorized: false,
            error: 'Only an active Super Administrator may register employee accounts.',
          });
          return;
        }
        if (!validateEmailFormat(targetEmail) || !isValidRole(targetRole)) {
          res.status(400).json({ authorized: false, error: 'Invalid employee email or role.' });
          return;
        }
        res.json({ authorized: true });
        return;
      }

      if (action === 'update_employee') {
        const targetUid = typeof req.body?.targetUid === 'string' ? req.body.targetUid : '';
        const targetEmail = typeof req.body?.targetEmail === 'string' ? req.body.targetEmail : '';
        const targetRole = req.body?.targetRole;
        const targetCreatedByUid =
          typeof req.body?.targetCreatedByUid === 'string' ? req.body.targetCreatedByUid : undefined;

        if (!targetUid || !validateEmailFormat(targetEmail) || !isValidRole(targetRole)) {
          res.status(400).json({ authorized: false, error: 'Invalid target user parameters.' });
          return;
        }

        const check = canModifyTargetUser({
          actorUid: decoded.uid,
          actorRole,
          actorIsActive,
          targetUid,
          targetEmail,
          targetRole,
          targetCreatedByUid,
        });

        if (!check.allowed) {
          res.status(403).json({ authorized: false, code: check.code, error: 'Action forbidden.' });
          return;
        }
        res.json({ authorized: true });
        return;
      }

      if (action === 'reset_employee_access') {
        if (!canCreateEmployeeAccount(actorRole, actorIsActive)) {
          res.status(403).json({
            authorized: false,
            error: 'Only an active Super Administrator may reset employee access.',
          });
          return;
        }
        res.json({ authorized: true });
        return;
      }

      if (action === 'inventory_write' || action === 'inventory_reserve') {
        const perms = getPermissionsForRole(actorRole, actorIsActive);
        const ok =
          action === 'inventory_write'
            ? perms.canRegisterProduct || perms.canReceiveStock || perms.canAdjustStock
            : perms.canReserveStock;
        if (!ok) {
          res.status(403).json({ authorized: false, error: 'Role lacks inventory permission.' });
          return;
        }
        res.json({ authorized: true });
        return;
      }

      res.status(400).json({ authorized: false, error: 'Unsupported RBAC action.' });
    },
  );

  if (!isProduction) {
    const vite = await createViteServer({
      server: {
        middlewareMode: { server: httpServer },
        ws: { server: httpServer },
      },
      appType: 'spa',
    });
    app.use(vite.middlewares);
  } else {
    const distDir = path.resolve(process.cwd(), 'dist');
    app.use(express.static(distDir));
    app.get('*', (_req, res) => {
      res.sendFile(path.join(distDir, 'index.html'));
    });
  }

  httpServer.listen(PORT, '0.0.0.0', () => {
    console.log(`BEU ERP server listening on port ${PORT}`);
  });
}

startServer().catch((err) => {
  console.error('Failed to start BEU ERP server:', err);
  process.exit(1);
});
