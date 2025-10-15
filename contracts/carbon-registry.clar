;; CarbonFarm - Carbon Registry Contract
;; Manages farm registration, carbon measurements, and verification

;; ====================
;; CONSTANTS AND ERROR CODES
;; ====================

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-FARM-NOT-FOUND (err u101))
(define-constant ERR-FARM-ALREADY-EXISTS (err u102))
(define-constant ERR-INVALID-MEASUREMENT (err u103))
(define-constant ERR-MEASUREMENT-NOT-FOUND (err u104))
(define-constant ERR-ALREADY-VERIFIED (err u105))
(define-constant ERR-VERIFICATION-EXPIRED (err u106))
(define-constant ERR-INSUFFICIENT-CARBON-CAPTURE (err u107))
(define-constant ERR-INVALID-VERIFIER (err u108))
(define-constant ERR-INVALID-PARAMETERS (err u109))

;; Contract constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant MAX-FARMS u10000)
(define-constant MIN-FARM-SIZE u1) ;; Minimum 1 acre
(define-constant MAX-FARM-SIZE u10000) ;; Maximum 10,000 acres
(define-constant VERIFICATION-PERIOD u1440) ;; ~10 days in blocks (10 min blocks)
(define-constant MIN-CARBON-PPM u1000) ;; Minimum 1000 ppm for meaningful measurement
(define-constant MAX-CARBON-PPM u100000) ;; Maximum 100,000 ppm (sanity check)
(define-constant BASELINE-PERIOD u52560) ;; ~1 year for baseline establishment

;; Status constants
(define-constant STATUS-ACTIVE "active")
(define-constant STATUS-INACTIVE "inactive")
(define-constant STATUS-SUSPENDED "suspended")
(define-constant STATUS-VERIFIED "verified")
(define-constant STATUS-PENDING "pending")

;; ====================
;; DATA STRUCTURES
;; ====================

;; Farm data structure
(define-map farms
  uint
  {
    id: uint,
    farmer: principal,
    name: (string-ascii 100),
    location: (string-ascii 200),
    size-acres: uint,
    baseline-carbon: uint,
    baseline-established-at: uint,
    registered-at: uint,
    status: (string-ascii 20),
    total-measurements: uint,
    verified-measurements: uint,
    last-measurement-at: uint
  }
)

;; Carbon measurement data structure
(define-map measurements
  { farm-id: uint, measurement-id: uint }
  {
    farm-id: uint,
    measurement-id: uint,
    carbon-ppm: uint,
    measurement-date: uint,
    submitted-by: principal,
    verifier: (optional principal),
    verified: bool,
    verification-date: (optional uint),
    notes: (string-ascii 500),
    laboratory: (optional (string-ascii 100)),
    sampling-depth: uint,
    sample-count: uint
  }
)

;; Farmer to farm mapping
(define-map farmer-farms
  { farmer: principal, index: uint }
  uint ;; farm-id
)

;; Farm count per farmer
(define-map farmer-farm-counts
  principal
  uint
)

;; Certified verifiers
(define-map certified-verifiers
  principal
  {
    verifier: principal,
    certification: (string-ascii 100),
    authorized: bool,
    verifications-performed: uint,
    registered-at: uint
  }
)

;; System statistics
(define-map system-stats
  { key: (string-ascii 30) }
  { value: uint }
)

;; ====================
;; DATA VARIABLES
;; ====================

(define-data-var next-farm-id uint u1)
(define-data-var next-measurement-id uint u1)
(define-data-var total-farms uint u0)
(define-data-var total-measurements uint u0)
(define-data-var system-paused bool false)
(define-data-var carbon-to-token-rate uint u10) ;; 10 tokens per ton CO2

;; ====================
;; PRIVATE FUNCTIONS
;; ====================

;; Initialize system statistics
(define-private (init-system-stats)
  (begin
    (map-set system-stats { key: "total-farms" } { value: u0 })
    (map-set system-stats { key: "active-farms" } { value: u0 })
    (map-set system-stats { key: "total-measurements" } { value: u0 })
    (map-set system-stats { key: "verified-measurements" } { value: u0 })
    (map-set system-stats { key: "total-carbon-captured" } { value: u0 })
    true
  )
)

;; Update system statistics
(define-private (update-system-stat (key (string-ascii 30)) (increment uint))
  (let
    ((current-stat (default-to { value: u0 } (map-get? system-stats { key: key }))))
    (map-set system-stats 
             { key: key } 
             { value: (+ (get value current-stat) increment) })
  )
)

;; Validate farm parameters
(define-private (validate-farm-params (name (string-ascii 100)) (location (string-ascii 200)) (size-acres uint))
  (and
    (> (len name) u0)
    (<= (len name) u100)
    (> (len location) u0)
    (<= (len location) u200)
    (>= size-acres MIN-FARM-SIZE)
    (<= size-acres MAX-FARM-SIZE)
  )
)

;; Validate measurement parameters
(define-private (validate-measurement-params (carbon-ppm uint) (sampling-depth uint) (sample-count uint))
  (and
    (>= carbon-ppm MIN-CARBON-PPM)
    (<= carbon-ppm MAX-CARBON-PPM)
    (> sampling-depth u0)
    (<= sampling-depth u100) ;; Max 100cm depth
    (> sample-count u0)
    (<= sample-count u100) ;; Max 100 samples
  )
)

;; Calculate carbon delta from baseline
(define-private (calculate-carbon-delta (current-carbon uint) (baseline-carbon uint))
  (if (> current-carbon baseline-carbon)
      (- current-carbon baseline-carbon)
      u0
  )
)

;; Check if measurement is within verification period
(define-private (is-within-verification-period (measurement-date uint))
  (<= (- stacks-block-height measurement-date) VERIFICATION-PERIOD)
)

;; Add farm to farmer's list
(define-private (add-farm-to-farmer (farmer principal) (farm-id uint))
  (let
    ((current-count (default-to u0 (map-get? farmer-farm-counts farmer))))
    (map-set farmer-farms { farmer: farmer, index: current-count } farm-id)
    (map-set farmer-farm-counts farmer (+ current-count u1))
  )
)

;; ====================
;; PUBLIC FUNCTIONS
;; ====================

;; Register a new farm
(define-public (register-farm 
                (name (string-ascii 100))
                (location (string-ascii 200))
                (size-acres uint)
                (initial-carbon-ppm uint))
  (let
    ((farm-id (var-get next-farm-id))
     (farmer tx-sender))
    
    ;; Validate parameters
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (validate-farm-params name location size-acres) ERR-INVALID-PARAMETERS)
    (asserts! (validate-measurement-params initial-carbon-ppm u30 u1) ERR-INVALID-MEASUREMENT)
    (asserts! (< (var-get total-farms) MAX-FARMS) ERR-INVALID-PARAMETERS)
    
    ;; Create farm record
    (map-set farms farm-id
             {
               id: farm-id,
               farmer: farmer,
               name: name,
               location: location,
               size-acres: size-acres,
               baseline-carbon: initial-carbon-ppm,
               baseline-established-at: stacks-block-height,
               registered-at: stacks-block-height,
               status: STATUS-ACTIVE,
               total-measurements: u1,
               verified-measurements: u0,
               last-measurement-at: stacks-block-height
             })
    
    ;; Add initial baseline measurement
    (map-set measurements
             { farm-id: farm-id, measurement-id: u1 }
             {
               farm-id: farm-id,
               measurement-id: u1,
               carbon-ppm: initial-carbon-ppm,
               measurement-date: stacks-block-height,
               submitted-by: farmer,
               verifier: none,
               verified: false,
               verification-date: none,
               notes: "Initial baseline measurement",
               laboratory: none,
               sampling-depth: u30,
               sample-count: u1
             })
    
    ;; Update farmer's farm list
    (add-farm-to-farmer farmer farm-id)
    
    ;; Update counters and statistics
    (var-set next-farm-id (+ farm-id u1))
    (var-set next-measurement-id (+ (var-get next-measurement-id) u1))
    (var-set total-farms (+ (var-get total-farms) u1))
    (var-set total-measurements (+ (var-get total-measurements) u1))
    (update-system-stat "total-farms" u1)
    (update-system-stat "active-farms" u1)
    (update-system-stat "total-measurements" u1)
    
    (ok farm-id)
  )
)

;; Submit a new carbon measurement
(define-public (submit-measurement 
                (farm-id uint)
                (carbon-ppm uint)
                (notes (string-ascii 500))
                (laboratory (optional (string-ascii 100)))
                (sampling-depth uint)
                (sample-count uint))
  (let
    ((measurement-id (var-get next-measurement-id))
     (submitter tx-sender)
     (farm (unwrap! (map-get? farms farm-id) ERR-FARM-NOT-FOUND)))
    
    ;; Validate parameters and authorization
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq submitter (get farmer farm)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status farm) STATUS-ACTIVE) ERR-NOT-AUTHORIZED)
    (asserts! (validate-measurement-params carbon-ppm sampling-depth sample-count) ERR-INVALID-MEASUREMENT)
    
    ;; Create measurement record
    (map-set measurements
             { farm-id: farm-id, measurement-id: measurement-id }
             {
               farm-id: farm-id,
               measurement-id: measurement-id,
               carbon-ppm: carbon-ppm,
               measurement-date: stacks-block-height,
               submitted-by: submitter,
               verifier: none,
               verified: false,
               verification-date: none,
               notes: notes,
               laboratory: laboratory,
               sampling-depth: sampling-depth,
               sample-count: sample-count
             })
    
    ;; Update farm statistics
    (map-set farms farm-id
             (merge farm
                    {
                      total-measurements: (+ (get total-measurements farm) u1),
                      last-measurement-at: stacks-block-height
                    }))
    
    ;; Update counters and statistics
    (var-set next-measurement-id (+ measurement-id u1))
    (var-set total-measurements (+ (var-get total-measurements) u1))
    (update-system-stat "total-measurements" u1)
    
    (ok measurement-id)
  )
)

;; Verify a carbon measurement (by certified verifier)
(define-public (verify-measurement 
                (farm-id uint)
                (measurement-id uint)
                (verification-notes (string-ascii 500)))
  (let
    ((verifier tx-sender)
     (measurement (unwrap! (map-get? measurements { farm-id: farm-id, measurement-id: measurement-id }) ERR-MEASUREMENT-NOT-FOUND))
     (verifier-info (unwrap! (map-get? certified-verifiers verifier) ERR-INVALID-VERIFIER))
     (farm (unwrap! (map-get? farms farm-id) ERR-FARM-NOT-FOUND)))
    
    ;; Validate authorization and timing
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (get authorized verifier-info) ERR-INVALID-VERIFIER)
    (asserts! (not (get verified measurement)) ERR-ALREADY-VERIFIED)
    (asserts! (is-within-verification-period (get measurement-date measurement)) ERR-VERIFICATION-EXPIRED)
    
    ;; Update measurement with verification
    (map-set measurements
             { farm-id: farm-id, measurement-id: measurement-id }
             (merge measurement
                    {
                      verifier: (some verifier),
                      verified: true,
                      verification-date: (some stacks-block-height),
                      notes: verification-notes ;; Replace with verification notes instead of concatenating
                    }))
    
    ;; Update farm verified measurement count
    (map-set farms farm-id
             (merge farm
                    { verified-measurements: (+ (get verified-measurements farm) u1) }))
    
    ;; Update verifier statistics
    (map-set certified-verifiers verifier
             (merge verifier-info
                    { verifications-performed: (+ (get verifications-performed verifier-info) u1) }))
    
    ;; Update system statistics
    (update-system-stat "verified-measurements" u1)
    
    ;; Calculate carbon delta and update total captured
    (let
      ((carbon-delta (calculate-carbon-delta (get carbon-ppm measurement) (get baseline-carbon farm))))
      (if (> carbon-delta u0)
          (update-system-stat "total-carbon-captured" carbon-delta)
          true)
    )
    
    (ok true)
  )
)

;; Register a certified verifier (only owner)
(define-public (register-verifier 
                (verifier-address principal)
                (certification (string-ascii 100)))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (> (len certification) u0) ERR-INVALID-PARAMETERS)
    
    (map-set certified-verifiers verifier-address
             {
               verifier: verifier-address,
               certification: certification,
               authorized: true,
               verifications-performed: u0,
               registered-at: stacks-block-height
             })
    
    (ok verifier-address)
  )
)

;; Update farm status (only owner or farmer)
(define-public (update-farm-status (farm-id uint) (new-status (string-ascii 20)))
  (let
    ((farm (unwrap! (map-get? farms farm-id) ERR-FARM-NOT-FOUND))
     (caller tx-sender))
    
    (asserts! (or (is-eq caller CONTRACT-OWNER) 
                  (is-eq caller (get farmer farm))) ERR-NOT-AUTHORIZED)
    
    (map-set farms farm-id
             (merge farm { status: new-status }))
    
    ;; Update active farm count if status changed to/from active
    (if (is-eq new-status STATUS-ACTIVE)
        (update-system-stat "active-farms" u1)
        (if (is-eq (get status farm) STATUS-ACTIVE)
            (update-system-stat "active-farms" (if (> (get value (default-to { value: u0 } 
                                                         (map-get? system-stats { key: "active-farms" }))) u0) u1 u0))
            true))
    
    (ok new-status)
  )
)

;; Update baseline carbon (only after verification)
(define-public (update-baseline (farm-id uint) (new-baseline uint))
  (let
    ((farm (unwrap! (map-get? farms farm-id) ERR-FARM-NOT-FOUND))
     (caller tx-sender))
    
    (asserts! (is-eq caller CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (validate-measurement-params new-baseline u30 u1) ERR-INVALID-MEASUREMENT)
    
    (map-set farms farm-id
             (merge farm 
                    { 
                      baseline-carbon: new-baseline,
                      baseline-established-at: stacks-block-height
                    }))
    
    (ok new-baseline)
  )
)

;; Toggle system pause (only owner)
(define-public (toggle-system-pause)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set system-paused (not (var-get system-paused)))
    (ok (var-get system-paused))
  )
)

;; ====================
;; READ-ONLY FUNCTIONS
;; ====================

;; Get farm information
(define-read-only (get-farm-info (farm-id uint))
  (map-get? farms farm-id)
)

;; Get measurement information
(define-read-only (get-measurement-info (farm-id uint) (measurement-id uint))
  (map-get? measurements { farm-id: farm-id, measurement-id: measurement-id })
)

;; Get farm count for farmer
(define-read-only (get-farmer-farm-count (farmer principal))
  (default-to u0 (map-get? farmer-farm-counts farmer))
)

;; Get farm ID by farmer and index
(define-read-only (get-farmer-farm (farmer principal) (index uint))
  (map-get? farmer-farms { farmer: farmer, index: index })
)

;; Calculate carbon captured since baseline
(define-read-only (calculate-carbon-capture (farm-id uint) (current-carbon-ppm uint))
  (match (map-get? farms farm-id)
    farm (ok (calculate-carbon-delta current-carbon-ppm (get baseline-carbon farm)))
    ERR-FARM-NOT-FOUND
  )
)

;; Get system statistics
(define-read-only (get-system-stat (key (string-ascii 30)))
  (map-get? system-stats { key: key })
)

;; Get verifier information
(define-read-only (get-verifier-info (verifier principal))
  (map-get? certified-verifiers verifier)
)

;; Check if verifier is authorized
(define-read-only (is-authorized-verifier (verifier principal))
  (match (map-get? certified-verifiers verifier)
    verifier-info (get authorized verifier-info)
    false
  )
)

;; Get total farms count
(define-read-only (get-total-farms)
  (var-get total-farms)
)

;; Get total measurements count
(define-read-only (get-total-measurements)
  (var-get total-measurements)
)

;; Check if system is paused
(define-read-only (is-system-paused)
  (var-get system-paused)
)

;; Get carbon to token conversion rate
(define-read-only (get-carbon-to-token-rate)
  (var-get carbon-to-token-rate)
)

;; Get next farm ID
(define-read-only (get-next-farm-id)
  (var-get next-farm-id)
)

;; Get next measurement ID
(define-read-only (get-next-measurement-id)
  (var-get next-measurement-id)
)

;; Check if farm is eligible for rewards
(define-read-only (is-farm-eligible-for-rewards (farm-id uint))
  (match (map-get? farms farm-id)
    farm (and 
           (is-eq (get status farm) STATUS-ACTIVE)
           (> (get verified-measurements farm) u0)
           (>= (- stacks-block-height (get baseline-established-at farm)) BASELINE-PERIOD))
    false
  )
)

;; ====================
;; CONTRACT INITIALIZATION
;; ====================

;; Initialize the contract
(init-system-stats)

;; title: carbon-registry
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

