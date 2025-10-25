;; Defect Resolution Escrow
;; Holds construction payments in escrow, tracks defect resolution, verifies completion, releases payments, and manages disputes

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-invalid-status (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-invalid-amount (err u106))
(define-constant err-all-defects-not-resolved (err u107))
(define-constant err-expired (err u108))
(define-constant err-not-expired (err u109))
(define-constant err-invalid-defect (err u110))

;; Escrow status codes
(define-constant status-active u1)
(define-constant status-completed u2)
(define-constant status-disputed u3)
(define-constant status-cancelled u4)
(define-constant status-expired u5)

;; Defect status codes
(define-constant defect-reported u1)
(define-constant defect-in-progress u2)
(define-constant defect-contractor-verified u3)
(define-constant defect-resolved u4)
(define-constant defect-disputed u5)

;; Data Variables
(define-data-var escrow-id-nonce uint u0)
(define-data-var defect-id-nonce uint u0)
(define-data-var total-escrows-created uint u0)
(define-data-var total-amount-escrowed uint u0)
(define-data-var total-amount-released uint u0)
(define-data-var platform-fee-percentage uint u100) ;; 1% in basis points

;; Data Maps

;; Escrow registry
(define-map escrows
  { escrow-id: uint }
  {
    homeowner: principal,
    contractor: principal,
    inspector: (optional principal),
    project-name: (string-ascii 100),
    total-amount: uint,
    amount-held: uint,
    amount-released: uint,
    status: uint,
    created-at: uint,
    expires-at: uint,
    completed-at: uint
  }
)

;; Defect tracking
(define-map defects
  { defect-id: uint }
  {
    escrow-id: uint,
    reported-by: principal,
    description: (string-ascii 200),
    category: (string-ascii 50),
    severity: uint,
    status: uint,
    reported-at: uint,
    contractor-verified-at: uint,
    homeowner-verified-at: uint,
    inspector-verified-at: uint,
    resolved-at: uint
  }
)

;; Escrow defect count tracking
(define-map escrow-defect-counts
  { escrow-id: uint }
  {
    total-defects: uint,
    resolved-defects: uint,
    disputed-defects: uint
  }
)

;; Escrow to defect mapping
(define-map escrow-defects
  { escrow-id: uint, defect-index: uint }
  { defect-id: uint }
)

;; User participation tracking
(define-map user-escrows
  { user: principal, index: uint }
  { escrow-id: uint, role: (string-ascii 20) }
)

(define-map user-escrow-count
  { user: principal }
  { count: uint }
)

;; Dispute votes
(define-map dispute-votes
  { defect-id: uint, voter: principal }
  { vote: bool, voted-at: uint }
)

;; User statistics
(define-map user-stats
  { user: principal }
  {
    escrows-as-homeowner: uint,
    escrows-as-contractor: uint,
    total-paid: uint,
    total-received: uint,
    disputes-filed: uint,
    disputes-won: uint
  }
)

;; Private Functions

(define-private (get-next-escrow-id)
  (let ((current-id (var-get escrow-id-nonce)))
    (var-set escrow-id-nonce (+ current-id u1))
    current-id
  )
)

(define-private (get-next-defect-id)
  (let ((current-id (var-get defect-id-nonce)))
    (var-set defect-id-nonce (+ current-id u1))
    current-id
  )
)

(define-private (calculate-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-percentage)) u10000)
)

(define-private (update-user-escrow-list (user principal) (escrow-id uint) (role (string-ascii 20)))
  (let (
    (count-data (default-to { count: u0 } (map-get? user-escrow-count { user: user })))
  )
    (map-set user-escrows
      { user: user, index: (get count count-data) }
      { escrow-id: escrow-id, role: role }
    )
    (map-set user-escrow-count
      { user: user }
      { count: (+ (get count count-data) u1) }
    )
  )
)

;; Public Functions

;; Create a new escrow for construction project
(define-public (create-escrow
  (contractor principal)
  (inspector (optional principal))
  (project-name (string-ascii 100))
  (amount uint)
  (duration-blocks uint)
)
  (let (
    (escrow-id (get-next-escrow-id))
    (expires-at (+ stacks-block-height duration-blocks))
  )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (not (is-eq tx-sender contractor)) err-unauthorized)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Create escrow record
    (map-set escrows
      { escrow-id: escrow-id }
      {
        homeowner: tx-sender,
        contractor: contractor,
        inspector: inspector,
        project-name: project-name,
        total-amount: amount,
        amount-held: amount,
        amount-released: u0,
        status: status-active,
        created-at: stacks-block-height,
        expires-at: expires-at,
        completed-at: u0
      }
    )
    
    ;; Initialize defect count
    (map-set escrow-defect-counts
      { escrow-id: escrow-id }
      { total-defects: u0, resolved-defects: u0, disputed-defects: u0 }
    )
    
    ;; Update user tracking
    (update-user-escrow-list tx-sender escrow-id "homeowner")
    (update-user-escrow-list contractor escrow-id "contractor")
    
    ;; Update statistics
    (var-set total-escrows-created (+ (var-get total-escrows-created) u1))
    (var-set total-amount-escrowed (+ (var-get total-amount-escrowed) amount))
    
    (ok escrow-id)
  )
)

;; Report a defect
(define-public (report-defect
  (escrow-id uint)
  (description (string-ascii 200))
  (category (string-ascii 50))
  (severity uint)
)
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) err-not-found))
    (defect-id (get-next-defect-id))
    (defect-counts (unwrap! (map-get? escrow-defect-counts { escrow-id: escrow-id }) err-not-found))
  )
    ;; Only homeowner can report defects
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (<= severity u5) err-invalid-defect)
    
    ;; Create defect record
    (map-set defects
      { defect-id: defect-id }
      {
        escrow-id: escrow-id,
        reported-by: tx-sender,
        description: description,
        category: category,
        severity: severity,
        status: defect-reported,
        reported-at: stacks-block-height,
        contractor-verified-at: u0,
        homeowner-verified-at: u0,
        inspector-verified-at: u0,
        resolved-at: u0
      }
    )
    
    ;; Update escrow defect mapping
    (map-set escrow-defects
      { escrow-id: escrow-id, defect-index: (get total-defects defect-counts) }
      { defect-id: defect-id }
    )
    
    ;; Update defect count
    (map-set escrow-defect-counts
      { escrow-id: escrow-id }
      (merge defect-counts { total-defects: (+ (get total-defects defect-counts) u1) })
    )
    
    (ok defect-id)
  )
)

;; Contractor marks defect as fixed
(define-public (mark-defect-fixed (defect-id uint))
  (let (
    (defect (unwrap! (map-get? defects { defect-id: defect-id }) err-not-found))
    (escrow (unwrap! (map-get? escrows { escrow-id: (get escrow-id defect) }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get contractor escrow)) err-unauthorized)
    (asserts! (or (is-eq (get status defect) defect-reported) 
                  (is-eq (get status defect) defect-in-progress)) err-invalid-status)
    
    (map-set defects
      { defect-id: defect-id }
      (merge defect {
        status: defect-contractor-verified,
        contractor-verified-at: stacks-block-height
      })
    )
    (ok true)
  )
)

;; Homeowner verifies defect resolution
(define-public (verify-defect-resolution (defect-id uint))
  (let (
    (defect (unwrap! (map-get? defects { defect-id: defect-id }) err-not-found))
    (escrow (unwrap! (map-get? escrows { escrow-id: (get escrow-id defect) }) err-not-found))
    (defect-counts (unwrap! (map-get? escrow-defect-counts { escrow-id: (get escrow-id defect) }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status defect) defect-contractor-verified) err-invalid-status)
    
    ;; Update defect status
    (map-set defects
      { defect-id: defect-id }
      (merge defect {
        status: defect-resolved,
        homeowner-verified-at: stacks-block-height,
        resolved-at: stacks-block-height
      })
    )
    
    ;; Update resolved count
    (map-set escrow-defect-counts
      { escrow-id: (get escrow-id defect) }
      (merge defect-counts { resolved-defects: (+ (get resolved-defects defect-counts) u1) })
    )
    
    (ok true)
  )
)

;; Release payment when all defects resolved
(define-public (release-payment (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) err-not-found))
    (defect-counts (unwrap! (map-get? escrow-defect-counts { escrow-id: escrow-id }) err-not-found))
    (amount-held (get amount-held escrow))
    (platform-fee (calculate-platform-fee amount-held))
    (contractor-payment (- amount-held platform-fee))
  )
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (is-eq (get total-defects defect-counts) (get resolved-defects defect-counts)) err-all-defects-not-resolved)
    
    ;; Release payment to contractor
    (try! (as-contract (stx-transfer? contractor-payment tx-sender (get contractor escrow))))
    
    ;; Update escrow
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        status: status-completed,
        amount-held: u0,
        amount-released: amount-held,
        completed-at: stacks-block-height
      })
    )
    
    ;; Update statistics
    (var-set total-amount-released (+ (var-get total-amount-released) amount-held))
    
    (ok true)
  )
)

;; Release partial payment
(define-public (release-partial-payment (escrow-id uint) (amount uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) err-not-found))
    (amount-held (get amount-held escrow))
    (platform-fee (calculate-platform-fee amount))
    (contractor-payment (- amount platform-fee))
  )
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (<= amount amount-held) err-insufficient-funds)
    (asserts! (> amount u0) err-invalid-amount)
    
    ;; Release partial payment
    (try! (as-contract (stx-transfer? contractor-payment tx-sender (get contractor escrow))))
    
    ;; Update escrow
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        amount-held: (- amount-held amount),
        amount-released: (+ (get amount-released escrow) amount)
      })
    )
    
    (var-set total-amount-released (+ (var-get total-amount-released) amount))
    
    (ok true)
  )
)

;; Dispute a defect resolution
(define-public (dispute-defect (defect-id uint))
  (let (
    (defect (unwrap! (map-get? defects { defect-id: defect-id }) err-not-found))
    (escrow (unwrap! (map-get? escrows { escrow-id: (get escrow-id defect) }) err-not-found))
    (defect-counts (unwrap! (map-get? escrow-defect-counts { escrow-id: (get escrow-id defect) }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status defect) defect-contractor-verified) err-invalid-status)
    
    ;; Update defect to disputed
    (map-set defects
      { defect-id: defect-id }
      (merge defect { status: defect-disputed })
    )
    
    ;; Update escrow status
    (map-set escrows
      { escrow-id: (get escrow-id defect) }
      (merge escrow { status: status-disputed })
    )
    
    ;; Update disputed count
    (map-set escrow-defect-counts
      { escrow-id: (get escrow-id defect) }
      (merge defect-counts { disputed-defects: (+ (get disputed-defects defect-counts) u1) })
    )
    
    (ok true)
  )
)

;; Cancel escrow (only if no defects reported)
(define-public (cancel-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) err-not-found))
    (defect-counts (unwrap! (map-get? escrow-defect-counts { escrow-id: escrow-id }) err-not-found))
    (amount-held (get amount-held escrow))
  )
    (asserts! (is-eq tx-sender (get homeowner escrow)) err-unauthorized)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (is-eq (get total-defects defect-counts) u0) err-invalid-status)
    
    ;; Return funds to homeowner
    (try! (as-contract (stx-transfer? amount-held tx-sender (get homeowner escrow))))
    
    ;; Update escrow
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        status: status-cancelled,
        amount-held: u0
      })
    )
    
    (ok true)
  )
)

;; Handle expired escrow
(define-public (handle-expired-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) err-not-found))
    (amount-held (get amount-held escrow))
  )
    (asserts! (>= stacks-block-height (get expires-at escrow)) err-not-expired)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    
    ;; Return funds to homeowner
    (try! (as-contract (stx-transfer? amount-held tx-sender (get homeowner escrow))))
    
    ;; Mark as expired
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        status: status-expired,
        amount-held: u0
      })
    )
    
    (ok true)
  )
)

;; Admin function to set platform fee
(define-public (set-platform-fee (new-fee-percentage uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee-percentage u500) err-invalid-amount) ;; Max 5%
    (var-set platform-fee-percentage new-fee-percentage)
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows { escrow-id: escrow-id })
)

(define-read-only (get-defect (defect-id uint))
  (map-get? defects { defect-id: defect-id })
)

(define-read-only (get-escrow-defect-counts (escrow-id uint))
  (map-get? escrow-defect-counts { escrow-id: escrow-id })
)

(define-read-only (get-escrow-defect (escrow-id uint) (defect-index uint))
  (map-get? escrow-defects { escrow-id: escrow-id, defect-index: defect-index })
)

(define-read-only (get-user-escrow (user principal) (index uint))
  (map-get? user-escrows { user: user, index: index })
)

(define-read-only (get-user-escrow-count (user principal))
  (default-to { count: u0 } (map-get? user-escrow-count { user: user }))
)

(define-read-only (get-platform-stats)
  {
    total-escrows: (var-get total-escrows-created),
    total-escrowed: (var-get total-amount-escrowed),
    total-released: (var-get total-amount-released),
    platform-fee: (var-get platform-fee-percentage)
  }
)

(define-read-only (get-user-stats (user principal))
  (map-get? user-stats { user: user })
)

;; title: defect-resolution-escrow
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

