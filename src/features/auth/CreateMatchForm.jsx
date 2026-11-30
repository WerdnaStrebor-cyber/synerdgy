// Licensor starts a new match (spec §3 steps 1-3): names it, picks match
// type (which slot the licensor occupies), and supplies the invitee's
// name/email. On submit, the create_match RPC creates the client/match/
// parties rows in one transaction and returns the magic-link token, which
// is shown for the licensor to send manually.
import { useState } from 'react'
import { supabase } from '../../lib/supabaseClient'
import { UploadFlow } from '../upload/UploadFlow'

export function CreateMatchForm() {
  const [matchName, setMatchName] = useState('')
  const [matchType, setMatchType] = useState(1)
  const [inviteeName, setInviteeName] = useState('')
  const [inviteeEmail, setInviteeEmail] = useState('')
  const [error, setError] = useState(null)
  const [submitting, setSubmitting] = useState(false)
  const [magicLink, setMagicLink] = useState(null)
  const [createdMatch, setCreatedMatch] = useState(null) // { id, match_code } — needed to hand into UploadFlow
  const [createdClient, setCreatedClient] = useState(null) // { client_code }
  const [uploading, setUploading] = useState(false)

  async function handleSubmit(e) {
    e.preventDefault()
    setError(null)
    setSubmitting(true)

    try {
      // One database call does everything: reuses (or creates) this
      // licensor's client row, creates the match and both party rows,
      // generates the codes and the invitee's magic-link token. It runs as
      // a single transaction, so a failure leaves nothing half-built.
      // See supabase/migrations/20261130114841_create_match_rpc_and_close_direct_writes.sql
      const { data, error: rpcError } = await supabase
        .rpc('create_match', {
          p_name: matchName,
          p_match_type: matchType,
          p_invitee_name: inviteeName,
          p_invitee_email: inviteeEmail,
        })
        .single()
      if (rpcError) throw rpcError

      setMagicLink(`${window.location.origin}/invite/${data.magic_link_token}`)
      setCreatedMatch({ id: data.match_id, match_code: data.match_code })
      setCreatedClient({ client_code: data.client_code })
    } catch (err) {
      setError(err.message)
    } finally {
      setSubmitting(false)
    }
  }

  if (uploading) {
    return (
      <UploadFlow
        matchId={createdMatch.id}
        projectCode={createdMatch.match_code}
        clientCode={createdClient.client_code}
      />
    )
  }

  if (magicLink) {
    return (
      <div style={{ maxWidth: 480 }}>
        <h3>Match created</h3>
        <p>
          Send this link to your invitee — Phase 7 (notifications) will
          eventually email it automatically; for now, copy and send it
          yourself.
        </p>
        <input readOnly value={magicLink} style={{ width: '100%' }} onFocus={(e) => e.target.select()} />
        <p style={{ marginTop: 16 }}>
          If your match type has you uploading first, you can start now —
          otherwise, wait for your invitee to finish and come back here.
        </p>
        <button onClick={() => setUploading(true)}>Start uploading your files</button>
      </div>
    )
  }

  return (
    <form onSubmit={handleSubmit} style={{ maxWidth: 400 }}>
      <h2>Start a new match</h2>

      <label style={{ display: 'block', marginBottom: 8 }}>
        Match name
        <input value={matchName} onChange={(e) => setMatchName(e.target.value)} required style={{ display: 'block', width: '100%' }} />
      </label>

      <fieldset style={{ marginBottom: 8 }}>
        <legend>Match type (spec §2)</legend>
        <label style={{ display: 'block' }}>
          <input type="radio" checked={matchType === 1} onChange={() => setMatchType(1)} />
          Type 1 — I upload first, invitee sees the matches
        </label>
        <label style={{ display: 'block' }}>
          <input type="radio" checked={matchType === 2} onChange={() => setMatchType(2)} />
          Type 2 — Invitee uploads first, I see the matches
        </label>
      </fieldset>

      <label style={{ display: 'block', marginBottom: 8 }}>
        Invitee name
        <input value={inviteeName} onChange={(e) => setInviteeName(e.target.value)} required style={{ display: 'block', width: '100%' }} />
      </label>

      <label style={{ display: 'block', marginBottom: 8 }}>
        Invitee email
        <input type="email" value={inviteeEmail} onChange={(e) => setInviteeEmail(e.target.value)} required style={{ display: 'block', width: '100%' }} />
      </label>

      {error && <p style={{ color: 'crimson' }}>{error}</p>}

      <button type="submit" disabled={submitting}>
        {submitting ? 'Creating...' : 'Create match'}
      </button>
    </form>
  )
}
