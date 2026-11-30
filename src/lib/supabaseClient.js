// Central Supabase client. Every part of the app imports from here rather
// than creating its own client, so there's exactly one connection config.
//
// The two values below come from environment variables — set them in a
// local .env file (see .env.example) and, separately, in Vercel's project
// settings for the deployed site. Never commit real keys to the repo.
import { createClient } from '@supabase/supabase-js'

// Both values are plain ASCII with no spaces. A value pasted into Vercel's
// settings can pick up invisible characters (zero-width spaces, non-breaking
// spaces, line breaks), and the browser then refuses to send the key in a
// request header ("String contains non ISO-8859-1 code point"). Strip
// anything outside printable ASCII, and say which characters were removed
// (as code points, never the value itself) so the setting can be fixed.
function cleanEnvValue(name, value) {
  if (!value) return value
  const removed = [...value].filter((c) => !/[\x21-\x7E]/.test(c))
  if (removed.length > 0) {
    const codes = removed.map((c) => 'U+' + c.codePointAt(0).toString(16).toUpperCase().padStart(4, '0'))
    console.warn(
      `${name} contained ${removed.length} invalid character(s) (${codes.join(', ')}), ` +
      'which were removed. Re-enter the value in the Vercel project settings.'
    )
  }
  return value.replace(/[^\x21-\x7E]/g, '')
}

const supabaseUrl = cleanEnvValue('VITE_SUPABASE_URL', import.meta.env.VITE_SUPABASE_URL)
const supabaseAnonKey = cleanEnvValue('VITE_SUPABASE_ANON_KEY', import.meta.env.VITE_SUPABASE_ANON_KEY)

if (!supabaseUrl || !supabaseAnonKey) {
  // Fails loudly at startup rather than silently breaking every DB call —
  // easier to diagnose "forgot to set .env" than a wall of failed requests.
  console.error(
    'Missing Supabase environment variables. Copy .env.example to .env ' +
    'and fill in your project URL and anon key from the Supabase dashboard.'
  )
}

export const supabase = createClient(supabaseUrl, supabaseAnonKey)
