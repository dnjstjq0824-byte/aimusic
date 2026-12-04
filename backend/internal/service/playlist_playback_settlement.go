package service

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"math/bits"
	"strings"
	"time"
	"unicode/utf8"

	"avibe-platform/backend/internal/domain"
	apcrypto "avibe-platform/backend/internal/pkg/crypto"
	"avibe-platform/backend/internal/pkg/imageproc"
	"avibe-platform/backend/internal/pkg/storage"
	"avibe-platform/backend/internal/repository"
)

// PlaylistService handles playlist CRUD with ownership checks.
type PlaylistService struct {
	repos        *repository.Repos
	storage      storage.Storage
	coversBucket string
}

// normalizePlaylistFields trims and bounds title/description. A nil
// description stays nil (Update: "leave unchanged").
func normalizePlaylistFields(title string, description *string) (string, *string, error) {
	title = strings.TrimSpace(title)
	if title == "" {
		return "", nil, fmt.Errorf("%w: title", domain.ErrInvalidInput)
	}
	if utf8.RuneCountInString(title) > domain.PlaylistTitleMax {
		return "", nil, fmt.Errorf("%w: title too long", domain.ErrInvalidInput)
	}
	if description != nil {
		d := strings.TrimSpace(*description)
		if utf8.RuneCountInString(d) > domain.PlaylistDescriptionMax {
			return "", nil, fmt.Errorf("%w: description too long", domain.ErrInvalidInput)
		}
		description = &d
	}
	return title, description, nil
}

// Create makes a playlist owned by userID.
func (s *PlaylistService) Create(ctx context.Context, ownerID, title string, description *string, isPublic bool) (*domain.Playlist, error) {
	title, description, err := normalizePlaylistFields(title, description)
	if err != nil {
		return nil, err
	}
	if description != nil && *description == "" {
		description = nil
	}
	p, err := s.repos.Playlists.Create(ctx, ownerID, title, description, isPublic)
	if err != nil {
		return nil, err
	}
	p.CoverSeeds = []string{}
	return p, nil
}

// Get returns a playlist visible to caller (owner or public).
func (s *PlaylistService) Get(ctx context.Context, callerID, playlistID string) (*domain.Playlist, error) {
	// S1: detail params may be uuid, short ID, or slug-shortID.
	p, _, _, err := s.repos.SEO.PlaylistByParam(ctx, playlistID)
	if err != nil {
		return nil, err
	}
	if p.OwnerUserID != callerID && !p.IsPublic && !p.IsOfficialCuration {
		return nil, domain.ErrForbidden
	}
	// PlaylistByParam resolves the address only; GetByID adds owner name
	// and READY-track stats.
	return s.repos.Playlists.GetByID(ctx, p.ID)
}

// ListMine returns the caller's playlists. With containsTrackID set, each
// playlist reports whether it already holds that track (picker state).
func (s *PlaylistService) ListMine(ctx context.Context, callerID, containsTrackID string) ([]*domain.Playlist, error) {
	list, err := s.repos.Playlists.ListByOwner(ctx, callerID)
	if err != nil || containsTrackID == "" {
		return list, err
	}
	holding, err := s.repos.Playlists.ContainingTrack(ctx, callerID, containsTrackID)
	if err != nil {
		return nil, err
	}
	for _, p := range list {
		has := holding[p.ID]
		p.ContainsTrack = &has
	}
	return list, nil
}

// ListPublic returns discoverable playlists for guests and rails.
func (s *PlaylistService) ListPublic(ctx context.Context, limit int) ([]*domain.Playlist, error) {
	return s.repos.Playlists.ListPublic(ctx, limit)
}

// Update edits title, description (nil = unchanged) and visibility; owner only.
func (s *PlaylistService) Update(ctx context.Context, callerID, playlistID, title string, description *string, isPublic bool) (*domain.Playlist, error) {
	title, description, err := normalizePlaylistFields(title, description)
	if err != nil {
		return nil, err
	}
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return nil, err
	}
	if err := s.repos.Playlists.Update(ctx, playlistID, title, description, isPublic); err != nil {
		return nil, err
	}
	return s.repos.Playlists.GetByID(ctx, playlistID)
}

// Delete removes a playlist; owner only.
func (s *PlaylistService) Delete(ctx context.Context, callerID, playlistID string) error {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return err
	}
	return s.repos.Playlists.Delete(ctx, playlistID)
}

// coverCacheControl is safe because the cover key embeds the JPEG SHA-256:
// same key always means same bytes.
const coverCacheControl = "public, max-age=31536000, immutable"

// coverObjectKey builds the content-addressed public key for a playlist
// cover: covers/playlists/<playlistID>/<sha256-of-jpeg>.jpg.
func coverObjectKey(playlistID string, jpeg []byte) string {
	sum := sha256.Sum256(jpeg)
	return "covers/playlists/" + playlistID + "/" + hex.EncodeToString(sum[:]) + ".jpg"
}

// SetCover validates and re-encodes an uploaded image as the playlist
// cover; owner only. Replacing a cover deletes the previous object.
func (s *PlaylistService) SetCover(ctx context.Context, callerID, playlistID string, data []byte) (*domain.Playlist, error) {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return nil, err
	}
	jpeg, err := imageproc.SquareJPEG(data)
	if err != nil {
		return nil, fmt.Errorf("%w: %s", domain.ErrInvalidInput, err.Error())
	}
	key := coverObjectKey(playlistID, jpeg)
	if err := s.storage.Put(ctx, s.coversBucket, key, jpeg, "image/jpeg", coverCacheControl); err != nil {
		return nil, err
	}
	p, err := s.repos.Playlists.GetByID(ctx, playlistID)
	if err != nil {
		return nil, err
	}
	old := p.CoverObjectKey
	if err := s.repos.Playlists.SetCover(ctx, playlistID, &key); err != nil {
		return nil, err
	}
	if old != nil && *old != key {
		_ = s.storage.Delete(ctx, s.coversBucket, *old)
	}
	return s.repos.Playlists.GetByID(ctx, playlistID)
}

// RemoveCover clears the owner-uploaded cover (back to the auto mosaic)
// and deletes its object; owner only. No cover is a silent success.
func (s *PlaylistService) RemoveCover(ctx context.Context, callerID, playlistID string) error {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return err
	}
	p, err := s.repos.Playlists.GetByID(ctx, playlistID)
	if err != nil {
		return err
	}
	if err := s.repos.Playlists.SetCover(ctx, playlistID, nil); err != nil {
		return err
	}
	if p.CoverObjectKey != nil {
		_ = s.storage.Delete(ctx, s.coversBucket, *p.CoverObjectKey)
	}
	return nil
}

// AddTrack appends a READY track; owner only. added=false reports a track
// that was already in the playlist (no duplicate entry is created).
func (s *PlaylistService) AddTrack(ctx context.Context, callerID, playlistID, trackID string) (bool, error) {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return false, err
	}
	track, err := s.repos.Tracks.GetByID(ctx, trackID)
	if err != nil {
		return false, err
	}
	if track.Status != domain.TrackReady {
		return false, domain.ErrNotStreamable
	}
	n, err := s.repos.Playlists.CountTracks(ctx, playlistID)
	if err != nil {
		return false, err
	}
	if n >= domain.PlaylistMaxTracks {
		return false, fmt.Errorf("%w: playlist is full (%d tracks)", domain.ErrInvalidInput, domain.PlaylistMaxTracks)
	}
	return s.repos.Playlists.AddTrack(ctx, playlistID, trackID)
}

// RemoveTrack removes an entry; owner only.
func (s *PlaylistService) RemoveTrack(ctx context.Context, callerID, playlistID, trackID string) error {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return err
	}
	return s.repos.Playlists.RemoveTrack(ctx, playlistID, trackID)
}

// Reorder rewrites entry order; owner only. All IDs must already belong.
func (s *PlaylistService) Reorder(ctx context.Context, callerID, playlistID string, trackIDs []string) error {
	if err := s.requireOwner(ctx, callerID, playlistID); err != nil {
		return err
	}
	current, err := s.repos.Playlists.ListTracks(ctx, playlistID)
	if err != nil {
		return err
	}
	currentIDs := make([]string, 0, len(current))
	for _, e := range current {
		currentIDs = append(currentIDs, e.TrackID)
	}
	if err := validateReorderIDs(currentIDs, trackIDs); err != nil {
		return err
	}
	return s.repos.Playlists.Reorder(ctx, playlistID, trackIDs)
}

// validateReorderIDs requires an exact permutation: same length, every ID
// already a member, no duplicates. Length + membership alone would accept
// [a,a] for [a,b] and corrupt positions.
func validateReorderIDs(currentIDs, trackIDs []string) error {
	if len(currentIDs) != len(trackIDs) {
		return fmt.Errorf("%w: reorder must include every track", domain.ErrInvalidInput)
	}
	known := map[string]bool{}
	for _, id := range currentIDs {
		known[id] = true
	}
	seen := map[string]bool{}
	for _, id := range trackIDs {
		if !known[id] {
			return fmt.Errorf("%w: unknown track in reorder", domain.ErrInvalidInput)
		}
		if seen[id] {
			return fmt.Errorf("%w: duplicate track in reorder", domain.ErrInvalidInput)
		}
		seen[id] = true
	}
	return nil
}

// ListTracks returns ordered entries visible to caller, each with its
// public-view track. The owner also sees non-READY (taken-down / in-review)
// entries so a reorder can always name every member.
func (s *PlaylistService) ListTracks(ctx context.Context, callerID, playlistID string) ([]*domain.PlaylistTrack, error) {
	p, err := s.Get(ctx, callerID, playlistID)
	if err != nil {
		return nil, err
	}
	isOwner := callerID != "" && p.OwnerUserID == callerID
	return s.repos.Playlists.ListTracksWithMeta(ctx, p.ID, !isOwner)
}

func (s *PlaylistService) requireOwner(ctx context.Context, callerID, playlistID string) error {
	if callerID == "" {
		return domain.ErrForbidden
	}
	p, err := s.repos.Playlists.GetByID(ctx, playlistID)
	if err != nil {
		return err
	}
	if p.OwnerUserID != callerID {
		return domain.ErrForbidden
	}
	return nil
}

// ValidStreamMs is the playback duration that counts as a valid stream.
const ValidStreamMs = 30000

const (
	maxPlaysPerHour      = 120
	maxTrackPlaysPerHour = 40
)

// heartbeatToleranceMs is the jitter allowance added to the elapsed time
// since the previous heartbeat. Clients report on a ~10s cadence, so one
// delayed tick legitimately carries ~20s; rapid-fire claims past elapsed +
// tolerance are clamped (B-06).
const heartbeatToleranceMs = 15000

// capPlayMs bounds one heartbeat's claimed play time to the real elapsed
// time since the previous heartbeat plus tolerance. Without a prior
// heartbeat the elapsed basis is zero, so the first claim caps at the
// tolerance alone. Negative playMs is rejected by the caller, never here.
func capPlayMs(playMs int, elapsed time.Duration, hasPrior bool) int {
	elapsedMs := int64(0)
	if hasPrior && elapsed > 0 {
		elapsedMs = elapsed.Milliseconds()
	}
	if limit := elapsedMs + heartbeatToleranceMs; int64(playMs) > limit {
		return int(limit)
	}
	return playMs
}

// HeartbeatInput is one playback progress report.
type HeartbeatInput struct {
	UserID     string
	TrackID    string
	PositionMs int
	PlayMs     int
	JTI        string
	IP         string
	UA         string
}

// HeartbeatOutput reports counting and fraud decisions.
type HeartbeatOutput struct {
	CountedAsPlay  bool `json:"countedAsPlay"`
	FraudSuspected bool `json:"fraudSuspected"`
}

// PlaybackService handles heartbeats with 30s valid-stream and fraud flags.
type PlaybackService struct {
	repos *repository.Repos
}

// Heartbeat logs playback, counts 30s+ plays, and flags fraud windows.
//
// Counting is cumulative: clients send small playMs deltas (~10s cadence), so
// the delta is added to the uncounted play_ms accumulated since the last
// counted play for this user+track, and the heartbeat that crosses the 30s
// threshold counts exactly once. Each delta is capped to the real elapsed
// time since the previous heartbeat plus tolerance, and the jti must match
// a grant this server issued (B-06).
func (s *PlaybackService) Heartbeat(ctx context.Context, in HeartbeatInput) (*HeartbeatOutput, error) {
	if in.PlayMs < 0 {
		return nil, fmt.Errorf("%w: playMs", domain.ErrInvalidInput)
	}
	track, err := s.repos.Tracks.GetByID(ctx, in.TrackID)
	if err != nil {
		return nil, err
	}
	if track.Status != domain.TrackReady {
		return nil, domain.ErrNotStreamable
	}
	// The heartbeat must follow a grant this server issued to this user for
	// this track (B-06). Taken-down tracks stay 403 above, so this gate only
	// sees streamable tracks.
	if in.JTI == "" {
		return nil, domain.ErrForbidden
	}
	granted, err := s.repos.Grants.VerifyGrant(ctx, in.JTI, in.UserID, in.TrackID)
	if err != nil {
		return nil, err
	}
	if !granted {
		return nil, domain.ErrForbidden
	}
	now := time.Now()
	last, hasPrior, err := s.repos.Streaming.LastHeartbeatAt(ctx, in.UserID, in.TrackID)
	if err != nil {
		return nil, err
	}
	playMs := capPlayMs(in.PlayMs, now.Sub(last), hasPrior)
	since := now.Add(-time.Hour)
	total, err := s.repos.Streaming.CountUserPlaysSince(ctx, in.UserID, since)
	if err != nil {
		return nil, err
	}
	perTrack, err := s.repos.Streaming.CountUserTrackPlaysSince(ctx, in.UserID, in.TrackID, since)
	if err != nil {
		return nil, err
	}
	fraud := total >= maxPlaysPerHour || perTrack >= maxTrackPlaysPerHour
	prior, err := s.repos.Streaming.SumPlayMsSinceLastCounted(ctx, in.UserID, in.TrackID)
	if err != nil {
		return nil, err
	}
	counted := !fraud && prior+playMs >= ValidStreamMs
	jti := &in.JTI
	var ip, ua *string
	if in.IP != "" {
		ip = &in.IP
	}
	if in.UA != "" {
		ua = &in.UA
	}
	if err := s.repos.Streaming.Insert(ctx, &domain.StreamingLog{
		UserID: &in.UserID, TrackID: &in.TrackID, PartnerID: &track.PartnerID,
		PlayMs: playMs, CountedAsPlay: counted, IP: ip, UserAgent: ua, HLSTokenJTI: jti,
	}); err != nil {
		return nil, err
	}
	if counted {
		if err := s.repos.Tracks.IncrementPlayCount(ctx, in.TrackID); err != nil {
			return nil, err
		}
	}
	if in.PositionMs >= 0 {
		if _, err := s.repos.Playback.UpsertState(ctx, in.UserID, in.TrackID, in.PositionMs); err != nil {
			return nil, err
		}
	}
	return &HeartbeatOutput{CountedAsPlay: counted, FraudSuspected: fraud}, nil
}

// GetState returns the resume position.
func (s *PlaybackService) GetState(ctx context.Context, userID, trackID string) (*domain.UserPlaybackState, error) {
	return s.repos.Playback.GetState(ctx, userID, trackID)
}

// RecentTracks returns the user's recently resumed READY tracks.
func (s *PlaybackService) RecentTracks(ctx context.Context, userID string, limit int) ([]*domain.Track, error) {
	return s.repos.Tracks.RecentTracks(ctx, userID, limit)
}

// SetPosition stores the resume position.
func (s *PlaybackService) SetPosition(ctx context.Context, userID, trackID string, positionMs int) (*domain.UserPlaybackState, error) {
	if positionMs < 0 {
		return nil, fmt.Errorf("%w: positionMs", domain.ErrInvalidInput)
	}
	return s.repos.Playback.UpsertState(ctx, userID, trackID, positionMs)
}

// Withholding per mille: business income 3.3% = 33/1000 (default),
// occasional other income 8.8% = 88/1000 (B9).
const (
	withholdingNumBusiness = 33
	withholdingNumOther    = 88
	withholdingDen         = 1000
)

// Partner share of attributed distribution revenue: 70/100 (방향결정서 §5-1).
const (
	partnerShareNum = 70
	partnerShareDen = 100
)

// SettlementService calculates partner settlements.
type SettlementService struct {
	repos  *repository.Repos
	cipher *apcrypto.Cipher
}

// SettlementInput carries the admin-attested revenue inputs for one
// settlement calculation. No in-system revenue ledger exists for the paid
// channels yet, so the period totals are attested from external books
// (store subscriptions, license/direct deals) and recorded on the row.
type SettlementInput struct {
	// StorePoolKRW is the total store-subscription pool collected for the
	// period, split across partners by qualified store play time.
	StorePoolKRW int64
	// DirectKRW is this partner's directly attributed revenue (direct
	// sales and license deals on their tracks).
	DirectKRW  int64
	IncomeType string
}

// withholdNum validates the input and resolves the withholding per-mille
// numerator (BUSINESS_33 default, OTHER_88 occasional income).
func (in SettlementInput) withholdNum() (int64, error) {
	if in.StorePoolKRW < 0 || in.DirectKRW < 0 {
		return 0, fmt.Errorf("%w: storePoolKrw/directKrw must be >= 0", domain.ErrInvalidInput)
	}
	incomeType := in.IncomeType
	if incomeType == "" {
		incomeType = domain.IncomeBusiness33
	}
	if !domain.ValidIncomeType(incomeType) {
		return 0, fmt.Errorf("%w: incomeType must be BUSINESS_33|OTHER_88", domain.ErrInvalidInput)
	}
	if incomeType == domain.IncomeOther88 {
		return withholdingNumOther, nil
	}
	return withholdingNumBusiness, nil
}

// splitSettlement7030 applies the 70:30 canon in pure integer math,
// flooring at each step. The pool share is capped at the pool so skew
// between the partner and total basis reads can never overpay.
func splitSettlement7030(storePool, direct, partnerSecs, totalSecs, withholdNum int64) (poolShare, attributed, gross, withholding, net int64) {
	if totalSecs > 0 && partnerSecs > 0 && storePool > 0 {
		poolShare = mulDivFloor(storePool, partnerSecs, totalSecs)
		if poolShare > storePool {
			poolShare = storePool
		}
	}
	attributed = poolShare + direct
	gross = mulDivFloor(attributed, partnerShareNum, partnerShareDen)
	withholding = mulDivFloor(gross, withholdNum, withholdingDen)
	net = gross - withholding
	return poolShare, attributed, gross, withholding, net
}

// mulDivFloor computes a*b/c with flooring division. The product runs in
// 128-bit space so large pools can never overflow into a negative payout;
// values past MaxInt64 saturate (callers cap to the pool where tighter).
// Callers pass positive operands only.
func mulDivFloor(a, b, c int64) int64 {
	hi, lo := bits.Mul64(uint64(a), uint64(b))
	if hi >= uint64(c) {
		return math.MaxInt64
	}
	q, _ := bits.Div64(hi, lo, uint64(c))
	if q > uint64(math.MaxInt64) {
		return math.MaxInt64
	}
	return int64(q)
}

// UpdateSettlementAccount stores bank + AES-256-GCM encrypted account number.
// It fails closed when no cipher is configured: plaintext is never stored.
func (s *SettlementService) UpdateSettlementAccount(ctx context.Context, partnerID, bank, accountNumber string) error {
	if partnerID == "" || strings.TrimSpace(bank) == "" || strings.TrimSpace(accountNumber) == "" {
		return fmt.Errorf("%w: partner/bank/accountNumber", domain.ErrInvalidInput)
	}
	if s.cipher == nil {
		return fmt.Errorf("%w: settlement encryption unavailable", domain.ErrInvalidInput)
	}
	enc, err := s.cipher.Encrypt([]byte(strings.TrimSpace(accountNumber)))
	if err != nil {
		return err
	}
	return s.repos.Partners.UpdateSettlement(ctx, partnerID, strings.TrimSpace(bank), enc)
}

// DecryptSettlementAccount opens an AES-256-GCM account value for payout use.
// Callers must never log or return the plaintext; prefer SettlementAccountPreview.
func (s *SettlementService) DecryptSettlementAccount(enc string) (string, error) {
	if s.cipher == nil {
		return "", fmt.Errorf("%w: settlement encryption unavailable", domain.ErrInvalidInput)
	}
	plain, err := s.cipher.Decrypt(enc)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

// SettlementAccountPreview returns the bank name and a masked account preview
// (all but the last 4 digits masked) for admin review screens.
func (s *SettlementService) SettlementAccountPreview(ctx context.Context, partnerID string) (bank, masked string, err error) {
	p, err := s.repos.Partners.GetByID(ctx, partnerID)
	if err != nil {
		return "", "", err
	}
	if p.SettlementBank != nil {
		bank = *p.SettlementBank
	}
	if p.SettlementAccountEncrypted == nil || *p.SettlementAccountEncrypted == "" {
		return bank, "", nil
	}
	plain, err := s.DecryptSettlementAccount(*p.SettlementAccountEncrypted)
	if err != nil {
		return "", "", err
	}
	digits := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, plain)
	if len(digits) <= 4 {
		return bank, "****", nil
	}
	return bank, strings.Repeat("*", len(digits)-4) + digits[len(digits)-4:], nil
}

// Calculate settles one partner period under the 70:30 canon (방향결정서
// §5-1): the store pool splits by qualified 30s+ store play time, direct
// revenue attributes in full, the partner keeps 70%, withholding applies,
// and violations forfeit (FORFEITED_VIOLATION, net zero). General streaming
// plays never create money. Business partners settle via tax invoice
// outside this flow (B9).
func (s *SettlementService) Calculate(ctx context.Context, partnerID string, start, end time.Time, in SettlementInput) (*domain.PartnerSettlement, error) {
	if partnerID == "" || !start.Before(end) {
		return nil, fmt.Errorf("%w: partner/period", domain.ErrInvalidInput)
	}
	num, err := in.withholdNum()
	if err != nil {
		return nil, err
	}
	incomeType := in.IncomeType
	if incomeType == "" {
		incomeType = domain.IncomeBusiness33
	}
	// Recalculation must never rewrite a decided payout: only a PENDING row
	// (or no row yet) may be (re)calculated.
	if cur, err := s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end); err == nil {
		if !canRecalculate(cur.Status) {
			return nil, fmt.Errorf("%w: only PENDING settlements can be recalculated (current %s)", domain.ErrInvalidInput, cur.Status)
		}
	} else if !errors.Is(err, domain.ErrNotFound) {
		return nil, err
	}
	partnerSecs, err := s.repos.Store.SumQualifiedStoreSecs(ctx, partnerID, start, end)
	if err != nil {
		return nil, err
	}
	totalSecs, err := s.repos.Store.SumQualifiedStoreSecsAll(ctx, start, end)
	if err != nil {
		return nil, err
	}
	playCount, err := s.repos.Store.CountPartnerPlaysInWindow(ctx, partnerID, start, end)
	if err != nil {
		return nil, err
	}
	_, _, gross, withholding, net := splitSettlement7030(in.StorePoolKRW, in.DirectKRW, partnerSecs, totalSecs, num)
	settlement := &domain.PartnerSettlement{
		PartnerID:          partnerID,
		PeriodStart:        start,
		PeriodEnd:          end,
		GrossAmountKRW:     gross,
		WithholdingKRW:     withholding,
		NetAmountKRW:       net,
		PlayCount:          playCount,
		StorePoolKRW:       in.StorePoolKRW,
		DirectKRW:          in.DirectKRW,
		StorePlaySecs:      partnerSecs,
		TotalStorePlaySecs: totalSecs,
		Status:             domain.SettlePending,
		IncomeType:         incomeType,
	}
	violated, err := s.ViolationActive(ctx, partnerID)
	if err != nil {
		return nil, err
	}
	if violated {
		reason := domain.ForfeitViolation
		settlement.Status = domain.SettleForfeited
		settlement.ForfeitureReason = &reason
		settlement.NetAmountKRW = 0
	}
	out, err := s.repos.Settlements.Upsert(ctx, settlement)
	if errors.Is(err, sql.ErrNoRows) {
		// Lost a race with Approve: the row is decided now, leave it alone.
		return nil, fmt.Errorf("%w: only PENDING settlements can be recalculated", domain.ErrInvalidInput)
	}
	return out, err
}

// ViolationActive reports whether the partner is suspended/terminated or has
// upheld takedowns on record.
func (s *SettlementService) ViolationActive(ctx context.Context, partnerID string) (bool, error) {
	profile, err := s.repos.Partners.GetByID(ctx, partnerID)
	if err != nil {
		return false, err
	}
	if profile.Status == domain.PartnerSuspended || profile.Status == domain.PartnerTerminated {
		return true, nil
	}
	upheld, err := s.repos.Disputes.CountUpheldByPartner(ctx, partnerID)
	if err != nil {
		return false, err
	}
	return upheld > 0, nil
}

// canHold reports whether a settlement in status may be held (P2-2 #12).
func canHold(status string) bool { return status == domain.SettlePending }

// canRelease reports whether a settlement in status may be released.
func canRelease(status string) bool { return status == domain.SettleHeld }

// canRecalculate reports whether a settlement in status may be recalculated:
// only PENDING rows (re-running the math before approval). Recalculating a
// decided row would silently rewrite an approved/paid payout.
func canRecalculate(status string) bool { return status == domain.SettlePending }

// canApprove reports whether a settlement in status may be approved: PENDING
// rows, plus APPROVED rows so re-approval stays idempotent. A PAID row must
// never move back to APPROVED.
func canApprove(status string) bool {
	return status == domain.SettlePending || status == domain.SettleApproved
}

// Approve moves a settlement to APPROVED (never from FORFEITED or HELD).
func (s *SettlementService) Approve(ctx context.Context, partnerID string, start, end time.Time) (*domain.PartnerSettlement, error) {
	cur, err := s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
	if err != nil {
		return nil, err
	}
	if cur.Status == domain.SettleForfeited {
		return nil, fmt.Errorf("%w: forfeited settlement", domain.ErrInvalidInput)
	}
	if cur.Status == domain.SettleHeld {
		return nil, fmt.Errorf("%w: held settlement must be released first", domain.ErrInvalidInput)
	}
	if !canApprove(cur.Status) {
		return nil, fmt.Errorf("%w: only PENDING settlements can be approved (current %s)", domain.ErrInvalidInput, cur.Status)
	}
	if err := s.repos.Settlements.Approve(ctx, cur.ID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			// Lost a race with MarkPaid/Hold: the row is decided now, leave it alone.
			return nil, fmt.Errorf("%w: only PENDING settlements can be approved", domain.ErrInvalidInput)
		}
		return nil, err
	}
	return s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
}

// Hold suspends a PENDING settlement while confirmed fraud is reviewed.
// Reason is required evidence; the actor is the holding admin.
func (s *SettlementService) Hold(ctx context.Context, partnerID string, start, end time.Time, reason, actorID string) (*domain.PartnerSettlement, error) {
	if partnerID == "" || !start.Before(end) {
		return nil, fmt.Errorf("%w: partner/period", domain.ErrInvalidInput)
	}
	if strings.TrimSpace(reason) == "" {
		return nil, fmt.Errorf("%w: hold reason", domain.ErrInvalidInput)
	}
	cur, err := s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
	if err != nil {
		return nil, err
	}
	if !canHold(cur.Status) {
		return nil, fmt.Errorf("%w: only PENDING settlements can be held", domain.ErrInvalidInput)
	}
	if err := s.repos.Settlements.Hold(ctx, cur.ID, strings.TrimSpace(reason), actorID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			// Lost a race with Approve/MarkPaid: the row is decided now, leave it alone.
			return nil, fmt.Errorf("%w: only PENDING settlements can be held", domain.ErrInvalidInput)
		}
		return nil, err
	}
	return s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
}

// Release returns a HELD settlement to PENDING for the normal flow.
func (s *SettlementService) Release(ctx context.Context, partnerID string, start, end time.Time) (*domain.PartnerSettlement, error) {
	if partnerID == "" || !start.Before(end) {
		return nil, fmt.Errorf("%w: partner/period", domain.ErrInvalidInput)
	}
	cur, err := s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
	if err != nil {
		return nil, err
	}
	if !canRelease(cur.Status) {
		return nil, fmt.Errorf("%w: only HELD settlements can be released", domain.ErrInvalidInput)
	}
	if err := s.repos.Settlements.Release(ctx, cur.ID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			// Lost a race: the row is no longer HELD, leave it alone.
			return nil, fmt.Errorf("%w: only HELD settlements can be released", domain.ErrInvalidInput)
		}
		return nil, err
	}
	return s.repos.Settlements.GetByPartnerPeriod(ctx, partnerID, start, end)
}

// MarkPaid records an executed bank transfer (APPROVED -> PAID exactly once).
// The transfer itself is manual; reference carries the bank slip number.
func (s *SettlementService) MarkPaid(ctx context.Context, partnerID string, start, end time.Time, reference string) (*domain.PartnerSettlement, error) {
	if partnerID == "" || !start.Before(end) {
		return nil, fmt.Errorf("%w: partner/period", domain.ErrInvalidInput)
	}
	if strings.TrimSpace(reference) == "" {
		return nil, fmt.Errorf("%w: payout reference (bank slip) is required", domain.ErrInvalidInput)
	}
	settlement, err := s.repos.Settlements.MarkPaid(ctx, partnerID, start, end, strings.TrimSpace(reference))
	if err != nil {
		if errors.Is(err, domain.ErrNotFound) {
			return nil, fmt.Errorf("%w: only APPROVED settlements can be marked paid", domain.ErrInvalidInput)
		}
		return nil, err
	}
	return settlement, nil
}
