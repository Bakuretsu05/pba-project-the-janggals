# analysis.R: every number, table and figure in the report "Is the Double 11
# discount real?"
#
# Run it from the report/ folder (the data paths are relative to it):
#   cd report
#   Rscript analysis.R
# The report (report.qmd) runs this script first, so rendering the report runs it
# too. It reads ../data/ only and writes the seven figures to figures/.
#
# Words used below (the report uses the same ones):
#   listing        one product sold by one platform (momo or PChome)
#   Double 11 price the price a listing charged at 15:07 on November 11
#   start date     the day the Double 11 price first took effect
#   30-day low     the lowest price in the 30 days before the start date
#   real discount  a Double 11 price strictly lower than its 30-day low (EU rule)
#   usual price    the price charged on the most days in September and October
#   crossed-out    the higher price shown struck through next to the price you pay

library(tidyverse)
library(infer)
library(broom)

reps <- 1000   # bootstrap draws, as in the course

# ---- 1. Load the data -------------------------------------------------------

products <- read_csv("../data/products.csv", show_col_types = FALSE)
scrapes  <- read_csv("../data/scrapes.csv", show_col_types = FALSE)

# BigGo's daily price at 15:07, Sep 1 to Nov 25, in 2025 and 2026. It is the
# lowest price shown on the listing's page.
biggo <- read_csv("../data/biggo.csv", show_col_types = FALSE) |>
    mutate(year = as.numeric(format(date, "%Y"))) |>
    select(year, date, platform, product_id, category, price)

# BigGo's change files: one row per price change, with the minute it happened.
# Only these tell us the day a price started. Coupang is not part of the study.
read_changes <- function(path, file_year) {
    read_csv(path, col_types = cols(.default = col_character())) |>
        filter(platform %in% c("momo", "pchome")) |>
        transmute(year = file_year, platform, product_id, price = as.numeric(price),
                  changed_at = as.POSIXct(changed_at, tz = "Asia/Taipei",
                                          format = "%Y-%m-%d %H:%M"),
                  row = row_number())   # keeps the file order for same-minute changes
}
changes <- bind_rows(
    read_changes("../data/source/biggo_price_changes.csv", 2025),
    read_changes("../data/source/biggo_price_changes_2026.csv", 2026))
stopifnot(!anyNA(changes$changed_at), !anyNA(changes$price))

nov11 <- function(year) as.Date(paste0(year, "-11-11"))

# Ten listings whose BigGo record names a different variant (colour, size) of
# the product. Used only in a robustness check.
variants <- tribble(
    ~platform, ~product_id,
    "pchome", "BEAU-005", "momo",   "BEAU-006", "momo",   "BEAU-011",
    "pchome", "FOOD-002", "pchome", "FOOD-003", "pchome", "FOOD-009",
    "momo",   "FOOD-026", "pchome", "FOOD-026", "momo",   "HOME-016",
    "pchome", "HOME-016") |>
    mutate(variant = TRUE)

# ---- 2. One row per listing and year ----------------------------------------

# The Double 11 price, and how long BigGo has recorded the listing that year
listings <- biggo |>
    group_by(year, platform, product_id, category) |>
    summarize(d11_price  = price[date == nov11(first(year))][1],
              first_day  = min(date),
              # days with a price in September and October
              days_sep_oct = sum(date < as.Date(paste0(first(year), "-11-01"))),
              .groups = "drop") |>
    filter(!is.na(d11_price)) |>
    # tracked = BigGo already recorded the price 30 days before Double 11 (by
    # Oct 12). Listings it was not tracking then have no usable history.
    mutate(tracked = first_day <= nov11(year) - 30) |>
    left_join(variants, by = c("platform", "product_id")) |>
    mutate(variant = !is.na(variant))

# Start date. Take every price change up to 15:07 on Nov 11. The last unbroken
# run of changes at the Double 11 price began when that price took effect. A
# change after 15:07 first shows in the next day's 15:07 price.
starts <- changes |>
    filter(changed_at <= as.POSIXct(paste(nov11(year), "15:07"), tz = "Asia/Taipei")) |>
    arrange(year, platform, product_id, changed_at, row) |>
    group_by(year, platform, product_id) |>
    mutate(run = cumsum(price != lag(price, default = -1))) |>
    filter(run == max(run)) |>
    summarize(change_price = first(price), start_time = first(changed_at),
              .groups = "drop") |>
    mutate(start_date = as.Date(format(start_time, "%Y-%m-%d")) +
               (format(start_time, "%H:%M") > "15:07"))

# Was the 15:07 price the same on each of the 30 days before Nov 11? Then the
# Double 11 price is simply the price that was already there.
no_change <- biggo |>
    inner_join(select(listings, year, platform, product_id, d11_price),
               by = c("year", "platform", "product_id")) |>
    filter(nov11(year) - date >= 1, nov11(year) - date <= 30) |>
    group_by(year, platform, product_id) |>
    summarize(no_change = n() == 30 & all(price == d11_price), .groups = "drop")

listings <- listings |>
    left_join(starts, by = c("year", "platform", "product_id")) |>
    left_join(no_change, by = c("year", "platform", "product_id"))

# ---- 3. The EU test ---------------------------------------------------------

# The 30-day low: the lowest 15:07 price in the 30 days before the start date
# (the course's window filter: date difference between 1 and 30 days)
window_low <- biggo |>
    inner_join(select(listings, year, platform, product_id, start_date),
               by = c("year", "platform", "product_id")) |>
    filter(start_date - date >= 1, start_date - date <= 30) |>
    group_by(year, platform, product_id) |>
    summarize(low_30 = min(price), days_in_window = n(), .groups = "drop")

listings <- listings |>
    left_join(window_low, by = c("year", "platform", "product_id")) |>
    mutate(outcome = case_when(
               no_change ~ "No change in 30 days",
               d11_price < low_30 ~ "Real discount",
               d11_price >= low_30 ~ "Changed, but not below the 30-day low"),
           real = if_else(outcome == "Real discount", 1, 0))

# The main test: listings BigGo tracked in BOTH years, so 2025 and 2026 compare
# the same listings
tracked_both <- listings |>
    filter(tracked) |>
    count(platform, product_id) |>
    filter(n == 2) |>
    select(platform, product_id)

# Who the main test leaves out: of all 300 listings, how many have the prices it
# needs in both years, in one year only, or in neither
coverage <- expand_grid(platform = c("momo", "pchome"), product_id = products$product_id) |>
    left_join(listings |>
                  filter(tracked) |>
                  mutate(year = paste0("in_", year)) |>
                  select(platform, product_id, year, tracked) |>
                  pivot_wider(names_from = year, values_from = tracked),
              by = c("platform", "product_id")) |>
    mutate(in_2025 = coalesce(in_2025, FALSE), in_2026 = coalesce(in_2026, FALSE)) |>
    count(in_2025, in_2026)

main <- listings |>
    semi_join(tracked_both, by = c("platform", "product_id"))

# Checks: every main-sample listing has an outcome, at least 20 days of prices in
# its 30-day window when its price changed, and the same Double 11 price in the
# daily and the change files
stopifnot(!anyNA(main$outcome),
          all(main$days_in_window[!main$no_change] >= 20),
          all(main$change_price == main$d11_price))

n_main_listings <- nrow(tracked_both)
n_main_products <- n_distinct(tracked_both$product_id)

# Shares per year, and the three outcome groups (Figure 5)
main_shares <- main |>
    count(year, outcome) |>
    group_by(year) |>
    mutate(share = n / sum(n)) |>
    ungroup()

# ---- 4. Uncertainty: redraw products 1,000 times ----------------------------

# A product's momo and PChome listings, and its two years, are not independent
# draws. So every range in the report redraws PRODUCTS with replacement (the
# course's rep_slice_sample on a table of products), then takes all of each
# drawn product's rows.
redraw_products <- function(data) {
    set.seed(1)
    data |>
        distinct(product_id) |>
        rep_slice_sample(prop = 1, replace = TRUE, reps = reps) |>
        inner_join(data, by = "product_id", relationship = "many-to-many")
}
range_95 <- function(stat) quantile(stat, c(0.025, 0.975), names = FALSE)

main_draws <- redraw_products(main)

# Headline table: share of real discounts per year, with its 95% range
headline <- main |>
    group_by(year) |>
    summarize(listings = n(), real_n = sum(real), share = mean(real)) |>
    left_join(main_draws |>
                  group_by(replicate, year) |>
                  summarize(stat = mean(real), .groups = "drop") |>
                  group_by(year) |>
                  summarize(lower = range_95(stat)[1], upper = range_95(stat)[2]),
              by = "year")

# Year comparison: each listing's change (2026 minus 2025), the course's
# change-outcome pattern. Its mean equals the difference in the two shares.
year_change <- main |>
    select(platform, product_id, year, real) |>
    pivot_wider(names_from = year, values_from = real, names_prefix = "real_") |>
    mutate(change = real_2026 - real_2025)

change_obs <- mean(year_change$change)
change_draws <- redraw_products(year_change) |>
    group_by(replicate) |>
    summarize(stat = mean(change))
change_range <- range_95(change_draws$stat)

# Test of "no change on average" (a point null of mean = 0). As infer does, shift
# every change so their mean is 0, redraw products, and see how often a mean as
# far from 0 as ours turns up.
null_draws <- year_change |>
    mutate(change = change - mean(change)) |>
    redraw_products() |>
    group_by(replicate) |>
    summarize(stat = mean(change))
change_p <- null_draws |> get_p_value(obs_stat = change_obs, direction = "two-sided")
change_p <- change_p$p_value

# How the same listing did in both years
both_years <- year_change |> count(real_2025, real_2026)

# ---- 5. Is it the same everywhere? Regression -------------------------------

# A linear regression of the 0/1 outcome, like the course's
# lm(purchase ~ treat_ind + factor(book)): each coefficient is a difference in
# the share of real discounts, in percentage points, against the baseline
# (momo, 3C, 2025).
# factor(levels = ) puts the baseline first, as in the course
reg_data <- function(d) {
    d |> mutate(platform = factor(platform, levels = c("momo", "pchome")),
                category = factor(category, levels = c("3C", "APPL", "BEAU", "FOOD", "HOME")),
                year     = factor(year, levels = c(2025, 2026)))
}
fit <- lm(real ~ platform + category + year, data = reg_data(main))
fit_glance <- glance(fit)

fit_draws <- main_draws |>
    group_by(replicate) |>
    group_modify(\(d, key) tidy(lm(real ~ platform + category + year, data = reg_data(d)))) |>
    ungroup()

reg_table <- tidy(fit, conf.int = TRUE) |>
    select(term, estimate, lm_low = conf.low, lm_high = conf.high, p.value) |>
    left_join(fit_draws |>
                  group_by(term) |>
                  summarize(lower = range_95(estimate)[1], upper = range_95(estimate)[2]),
              by = "term")

# ---- 6. When did Double 11 prices start? -------------------------------------

changed <- main |> filter(!no_change)
start_summary <- changed |>
    group_by(year) |>
    summarize(changed = n(),
              on_nov11 = sum(start_date == nov11(year)),
              median_start = median(start_date))

# The same rule with the 30 days counted back from Nov 11 instead of from the
# start date: is the Nov 11 price below every price of Oct 12 to Nov 10?
from_nov11 <- biggo |>
    inner_join(select(main, year, platform, product_id, d11_price),
               by = c("year", "platform", "product_id")) |>
    filter(nov11(year) - date >= 1, nov11(year) - date <= 30) |>
    group_by(year, platform, product_id) |>
    summarize(below = first(d11_price) < min(price), .groups = "drop") |>
    group_by(year) |>
    summarize(share = mean(below))

# ---- 7. The two extra tests (2026) -------------------------------------------

# Listings that showed a crossed-out price above the price you pay in the 15:07
# scrape on Nov 11, 2026. The price you pay is the lowest one: BigGo's, or the
# lowest on the page. Some PChome pages cross out their own regular price and
# show a lower offer price (own_price); they count too.
crossed <- scrapes |>
    filter(slot == "15:07", date == as.Date("2026-11-11"), !is.na(original_price)) |>
    left_join(listings |> filter(year == 2026) |> select(platform, product_id, d11_price),
              by = c("platform", "product_id")) |>
    filter(original_price > pmin(lowest_shown_price, d11_price, na.rm = TRUE)) |>
    select(platform, product_id, crossed_out = original_price, page_price = sale_price) |>
    mutate(own_price = crossed_out == page_price)

# Usual price: the price charged on the most days in Sep-Oct (if two prices
# tie, the higher one)
usual_price <- function(x) {
    counts <- table(x)
    max(as.numeric(names(counts)[counts == max(counts)]))
}

biggo26 <- biggo |> filter(year == 2026)

extra <- crossed |>
    inner_join(filter(listings, year == 2026), by = c("platform", "product_id")) |>
    # at least 14 days of September-October prices to find the usual price
    filter(days_sep_oct >= 14) |>
    left_join(biggo26 |>
                  group_by(platform, product_id) |>
                  summarize(usual = usual_price(price[date < as.Date("2026-11-01")]),
                            highest = max(price),   # highest price Sep 1 - Nov 25
                            .groups = "drop"),
              by = c("platform", "product_id")) |>
    mutate(claimed = 1 - d11_price / crossed_out,
           saving  = 1 - d11_price / usual,
           gap     = claimed - saving,
           # was the crossed-out price ever the price, any day Sep 1 - Nov 25?
           ever_charged = highest >= crossed_out)

extra_draws <- redraw_products(extra) |>
    group_by(replicate) |>
    summarize(stat = mean(gap))
gap_range <- range_95(extra_draws$stat)

extra_summary <- extra |>
    summarize(listings = n(), products = n_distinct(product_id),
              mean_claimed = mean(claimed), mean_saving = mean(saving),
              mean_gap = mean(gap),
              median_claimed = median(claimed), median_saving = median(saving),
              saving_zero_or_less = mean(saving <= 0),
              n_saving_zero_or_less = sum(saving <= 0),
              n_saving_20_or_more = sum(saving >= 0.2),
              claim_over_double = mean(claimed > 2 * saving),
              crossed_is_usual = sum(crossed_out == usual),
              ever_charged = sum(ever_charged))

# The same, for each platform, and for the two kinds of crossed-out price
charged_by_platform <- extra |>
    group_by(platform) |>
    summarize(listings = n(), charged = sum(ever_charged))
charged_by_kind <- extra |>
    group_by(own_price) |>
    summarize(listings = n(), charged = sum(ever_charged),
              mean_claimed = mean(claimed), mean_saving = mean(saving))
charged_draws <- redraw_products(extra) |>
    group_by(replicate) |>
    summarize(stat = mean(ever_charged))
charged_range <- range_95(charged_draws$stat)

# Are the crossed-out prices real? Four more looks at them.
listing_id <- c("platform", "product_id")

# (1) how far the ones never charged sit above the highest price we saw
never_charged <- extra |>
    filter(!ever_charged) |>
    mutate(above_highest = crossed_out / highest - 1)

# (2) charged at any time in all our BigGo data, 2025 and older records included
all_prices <- bind_rows(select(biggo, platform, product_id, price),
                        select(changes, platform, product_id, price)) |>
    group_by(platform, product_id) |>
    summarize(highest_all = max(price), .groups = "drop")

# (3) the same crossed-out price shown in October, and still shown on Nov 25
crossed_shown <- scrapes |>
    filter(slot == "15:07", !is.na(original_price)) |>
    inner_join(select(extra, platform, product_id, crossed_out), by = listing_id) |>
    filter(original_price == crossed_out)

# (4) charged in our own scrapes, which record the price before checkout offers
#     (BigGo's price is after them)
scraped_highest <- scrapes |>
    group_by(platform, product_id) |>
    summarize(highest_scraped = max(sale_price, na.rm = TRUE), .groups = "drop")

crossed_facts <- list(
    never_charged    = nrow(never_charged),
    median_above     = median(never_charged$above_highest),
    have_2025        = nrow(semi_join(extra, filter(biggo, year == 2025), by = listing_id)),
    charged_any_time = extra |> left_join(all_prices, by = listing_id) |>
        summarize(n = sum(highest_all >= crossed_out)) |> pull(n),
    same_in_october  = crossed_shown |> filter(date <= as.Date("2026-10-31")) |>
        distinct(platform, product_id) |> nrow(),
    same_on_nov25    = crossed_shown |> filter(date == as.Date("2026-11-25")) |> nrow(),
    charged_before_offers = extra |> left_join(scraped_highest, by = listing_id) |>
        summarize(n = sum(ever_charged | highest_scraped >= crossed_out)) |> pull(n)
)

# ---- 8. How good is the data? BigGo against our own scrapes ------------------

# Every listing-day both have, Oct 19 to Nov 11, 2026. BigGo shows the lowest
# price on the page, so it is compared with our lowest_shown_price. After BigGo's
# last record of a listing, data/biggo.csv keeps its last price only if all our
# later scrapes show the same one. Those days match by design, so they are left
# out: only days up to BigGo's last record test BigGo.
last_record <- changes |>
    filter(year == 2026) |>
    group_by(platform, product_id) |>
    summarize(last_record = as.Date(format(max(changed_at), "%Y-%m-%d")), .groups = "drop")
all_days <- scrapes |>
    filter(slot == "15:07", date <= as.Date("2026-11-11")) |>
    inner_join(biggo26, by = c("date", "platform", "product_id")) |>
    left_join(last_record, by = c("platform", "product_id")) |>
    mutate(same = price == lowest_shown_price)
agreement <- filter(all_days, date <= last_record)
kept_days <- filter(all_days, date > last_record)
# main-test listings whose 2026 Double 11 price was kept in this way
n_kept_d11 <- main |>
    filter(year == 2026) |>
    left_join(last_record, by = c("platform", "product_id")) |>
    summarize(n = sum(last_record < as.Date("2026-11-11"))) |>
    pull(n)
agree_all <- mean(agreement$same)
agree_by_platform <- agreement |>
    group_by(platform) |>
    summarize(days = n(), share = mean(same))
# where they differ, how often BigGo has the lower price (it also catches
# conditional prices, such as member prices, that our scrape can miss)
biggo_lower <- agreement |>
    filter(!same) |>
    summarize(days = n(), biggo_lower = mean(price < lowest_shown_price))

# ---- 9. Robustness ----------------------------------------------------------

share_by_year <- function(d) {
    d |> group_by(year) |>
        summarize(n = n(), share = mean(real))
}

# (a) without the variant listings (8 of the ten are in the main test)
rob_variants <- share_by_year(filter(main, !variant))
n_variants <- sum(main$variant[main$year == 2026])

# (b) all listings tracked in that year, not only those tracked in both
rob_each_year <- share_by_year(filter(listings, tracked))

# (c) the 30-day low at any time of day, from the change files (catches short
#     flash prices that the 15:07 reading misses). The low is the price in
#     effect when the window opened, or any later change before the start.
window_any_time <- changed |>
    mutate(opens = start_time - 30 * 86400) |>
    select(year, platform, product_id, opens, start_time) |>
    inner_join(changes, by = c("year", "platform", "product_id")) |>
    arrange(year, platform, product_id, changed_at, row) |>
    group_by(year, platform, product_id) |>
    summarize(at_open = last(price[changed_at <= first(opens)]),
              inside  = suppressWarnings(min(price[changed_at > first(opens) &
                                                   changed_at < first(start_time)])),
              .groups = "drop") |>
    mutate(low_any_time = pmin(at_open, inside, na.rm = TRUE))
any_time <- main |>
    left_join(window_any_time, by = c("year", "platform", "product_id")) |>
    mutate(real_main = real,
           real = if_else(!no_change & d11_price < pmin(low_30, low_any_time, na.rm = TRUE),
                          1, 0))
rob_any_time <- share_by_year(any_time)

# How big is that drop? (Short prices in the 30 days before can only lower the share.)
any_time_drop <- any_time |>
    group_by(year) |>
    summarize(listings_lost = sum(real_main - real), drop = mean(real_main - real))

# (c2) any time of day on both sides: the lowest price on Nov 11 itself, and the
#      lowest price in the 30 days before THAT price started
in_force <- changes |>
    semi_join(main, by = c("year", "platform", "product_id")) |>
    arrange(year, platform, product_id, changed_at, row) |>
    group_by(year, platform, product_id) |>
    mutate(until = lead(changed_at, default = as.POSIXct("2100-01-01", tz = "Asia/Taipei")),
           run = cumsum(price != lag(price, default = -1)),
           day_start = as.POSIXct(paste(nov11(year), "00:00"), tz = "Asia/Taipei"),
           on_nov11 = changed_at < day_start + 86400 & until > day_start) |>
    mutate(low_nov11 = min(price[on_nov11])) |>
    group_by(year, platform, product_id, run) |>
    mutate(run_start = min(changed_at), run_on_nov11 = any(on_nov11)) |>
    group_by(year, platform, product_id) |>
    mutate(low_start = min(run_start[run_on_nov11 & price == low_nov11]))
both_sides <- in_force |>
    summarize(low_nov11 = first(low_nov11),
              low_before = suppressWarnings(min(price[changed_at < low_start &
                                                          until > low_start - 30 * 86400])),
              .groups = "drop") |>
    right_join(main, by = c("year", "platform", "product_id")) |>
    mutate(cheaper_hour = low_nov11 < d11_price,
           real = if_else(is.finite(low_before) & low_nov11 < low_before &
                              (!no_change | cheaper_hour), 1, 0))
rob_both_sides <- share_by_year(both_sides)
n_cheaper_hour <- both_sides |> group_by(year) |> summarize(n = sum(cheaper_hour))

# (d) 2026: only the listings that showed a crossed-out price on Nov 11
rob_crossed <- main |>
    filter(year == 2026) |>
    semi_join(crossed, by = c("platform", "product_id")) |>
    share_by_year()

# Listings whose price had not changed in 30 days but still showed a
# crossed-out price on Double 11 (2026)
unchanged_crossed <- main |>
    filter(year == 2026, no_change) |>
    summarize(unchanged = n(),
              with_crossed = sum(paste(platform, product_id) %in%
                                     paste(crossed$platform, crossed$product_id)))

# (e) redrawing listings instead of products: the course's default bootstrap
listing_ci <- function(y) {
    set.seed(1)
    main |>
        filter(year == y) |>
        mutate(real_text = if_else(real == 1, "Real", "Not real")) |>
        specify(response = real_text, success = "Real") |>
        generate(reps = reps, type = "bootstrap") |>
        calculate(stat = "prop") |>
        get_ci(level = 0.95, type = "percentile")
}
rob_listing_ci <- bind_rows(listing_ci(2025) |> mutate(year = 2025),
                            listing_ci(2026) |> mutate(year = 2026))
set.seed(1)
rob_listing_change_ci <- year_change |>
    specify(response = change) |>
    generate(reps = reps, type = "bootstrap") |>
    calculate(stat = "mean") |>
    get_ci(level = 0.95, type = "percentile")

# (f) the course's two-group permutation test, which treats the two years as
#     independent samples (conservative here, since the listings are the same)
set.seed(1)
perm_null <- main |>
    mutate(real_text = if_else(real == 1, "Real", "Not real"),
           year = factor(year)) |>
    specify(real_text ~ year, success = "Real") |>
    hypothesize(null = "independence") |>
    generate(reps = reps, type = "permute") |>
    calculate(stat = "diff in props", order = c("2026", "2025"))
perm_p <- perm_null |> get_p_value(obs_stat = change_obs, direction = "both")
perm_p <- perm_p$p_value

# (g) Double 11 as one sale: some prices reached their Double 11 level, left it
#     and came back by November 11. The main test counts the 30 days back from
#     the return (the EU rule). Here they count back from the first stretch of
#     days at that price that reaches into November 1 to 11.
first_stretch <- biggo |>
    inner_join(select(changed, year, platform, product_id, d11_price, start_date),
               by = c("year", "platform", "product_id")) |>
    filter(date <= nov11(year)) |>
    arrange(year, platform, product_id, date) |>
    group_by(year, platform, product_id) |>
    mutate(stretch = cumsum(price != lag(price, default = -1))) |>
    group_by(year, platform, product_id, stretch) |>
    filter(price == d11_price, max(date) >= as.Date(paste0(year, "-11-01"))) |>
    group_by(year, platform, product_id) |>
    summarize(sale_start = min(date, start_date), .groups = "drop")
one_sale_low <- biggo |>
    inner_join(first_stretch, by = c("year", "platform", "product_id")) |>
    filter(sale_start - date >= 1, sale_start - date <= 30) |>
    group_by(year, platform, product_id) |>
    summarize(low_one_sale = min(price), .groups = "drop")
one_sale <- main |>
    left_join(one_sale_low, by = c("year", "platform", "product_id")) |>
    mutate(real = if_else(!no_change & !is.na(low_one_sale) & d11_price < low_one_sale,
                          1, 0))
rob_one_sale <- share_by_year(one_sale)
one_sale_range <- redraw_products(one_sale) |>
    group_by(replicate, year) |>
    summarize(stat = mean(real), .groups = "drop") |>
    group_by(year) |>
    summarize(lower = range_95(stat)[1], upper = range_95(stat)[2])

# (h) a longer look-back: the lowest price on any day from September 1 (the first
#     day of our daily prices) to the start date, not only the last 30 days
low_since_sep1 <- biggo |>
    inner_join(select(main, year, platform, product_id, start_date),
               by = c("year", "platform", "product_id")) |>
    filter(date < start_date) |>
    group_by(year, platform, product_id) |>
    summarize(low_sep1 = min(price), .groups = "drop")
look_back <- main |>
    left_join(low_since_sep1, by = c("year", "platform", "product_id")) |>
    mutate(real_main = real,
           real = if_else(!no_change & d11_price < low_sep1, 1, 0))
rob_look_back <- share_by_year(look_back)
look_back_lost <- look_back |>
    group_by(year) |>
    summarize(listings_lost = sum(real_main - real))

# (i) against the usual price instead, for the main-test listings in both years
usual_both_years <- biggo |>
    filter(format(date, "%m") %in% c("09", "10")) |>
    semi_join(main, by = c("year", "platform", "product_id")) |>
    group_by(year, platform, product_id) |>
    summarize(usual = usual_price(price), .groups = "drop") |>
    right_join(main, by = c("year", "platform", "product_id")) |>
    mutate(below_usual = d11_price < usual)
below_usual <- usual_both_years |>
    group_by(year) |>
    summarize(n = sum(below_usual), share = mean(below_usual))

# (j) the China Consumers Association's question: was the Double 11 price lower
#     than the price on every other day from October 21 to November 21?
china_rule <- biggo |>
    inner_join(select(main, year, platform, product_id, d11_price),
               by = c("year", "platform", "product_id")) |>
    filter(date >= as.Date(paste0(year, "-10-21")), date <= as.Date(paste0(year, "-11-21")),
           date != nov11(year)) |>
    group_by(year, platform, product_id) |>
    summarize(pass = all(price > d11_price), .groups = "drop") |>
    group_by(year) |>
    summarize(n = sum(pass), share = mean(pass))

# How big were the real discounts? (percent below the 30-day low)
real_size <- main |>
    filter(real == 1) |>
    group_by(year) |>
    summarize(median_cut = median(1 - d11_price / low_30))

# Middle group: as cheap, or cheaper, on an October day inside its 30-day window?
cheap_in_october <- biggo |>
    inner_join(main |>
                   filter(outcome == "Changed, but not below the 30-day low") |>
                   select(year, platform, product_id, d11_price, start_date),
               by = c("year", "platform", "product_id")) |>
    filter(format(date, "%m") == "10", start_date - date >= 1, start_date - date <= 30,
           price <= d11_price) |>
    distinct(year, platform, product_id) |>
    count(year)

# ---- 9b. Small appliances against the other four categories --------------------

appliance_shares <- main |>
    mutate(group = if_else(category == "APPL", "Small appliances", "Other four")) |>
    group_by(group, year) |>
    summarize(listings = n(), real_n = sum(real), share = mean(real), .groups = "drop")
category_shares <- main |>
    group_by(category, year) |>
    summarize(listings = n(), real_n = sum(real), share = mean(real), .groups = "drop")
change_by_listing <- year_change |>
    left_join(distinct(main, platform, product_id, category), by = c("platform", "product_id"))
appliance_draws <- redraw_products(change_by_listing) |>
    group_by(replicate) |>
    summarize(share_2026 = mean(real_2026[category == "APPL"]),
              change_appl = mean(change[category == "APPL"]),
              change_rest = mean(change[category != "APPL"]))
appliance_range <- list(share_2026  = range_95(appliance_draws$share_2026),
                        change      = range_95(appliance_draws$change_appl),
                        change_rest = range_95(appliance_draws$change_rest))
# We looked at five categories and one stood out. How often would shuffled
# category labels give any category a gap in change this large?
largest_gap <- function(d) {
    max(abs(sapply(unique(d$category), \(k) mean(d$change[d$category == k]) -
                                             mean(d$change[d$category != k]))))
}
product_category <- distinct(change_by_listing, product_id, category)
set.seed(1)
shuffled_gaps <- replicate(reps, {
    shuffled <- product_category |> mutate(category = sample(category))
    change_by_listing |>
        select(-category) |>
        left_join(shuffled, by = "product_id") |>
        largest_gap()
})
appliance_p <- mean(shuffled_gaps >= largest_gap(change_by_listing))

# ---- 10. Numbers that describe the data ---------------------------------------

data_facts <- list(
    products      = nrow(products),
    per_category  = count(products, category)$n,
    biggo_rows    = nrow(read_csv("../data/biggo.csv", show_col_types = FALSE)),
    scrape_rows   = nrow(scrapes),
    scrape_runs   = n_distinct(scrapes$run_started_at),
    scrape_first  = min(scrapes$date),
    scrape_last   = max(scrapes$date),
    with_d11      = count(listings, year)$n,          # 2025, 2026
    tracked       = count(filter(listings, tracked), year)$n,
    crossed_n     = nrow(crossed)
)

# ---- 11. Figures ------------------------------------------------------------

theme_set(theme_minimal(base_size = 10) +
              theme(panel.grid.minor = element_blank(),
                    plot.caption = element_text(color = "gray40", hjust = 0),
                    plot.title.position = "plot",
                    plot.caption.position = "plot"))
blue <- "steelblue"
red  <- "indianred1"

# Figure 1: one listing, step by step. momo's MOCCA instant coffee (FOOD-027)
# in 2026 shows all three tests at once.
ex_key   <- tibble(platform = "momo", product_id = "FOOD-027")
ex       <- semi_join(filter(main, year == 2026), ex_key, by = c("platform", "product_id"))
ex_extra <- semi_join(extra, ex_key, by = c("platform", "product_id"))
ex_daily <- semi_join(biggo26, ex_key, by = c("platform", "product_id"))
ex_window_start <- ex$start_date - 30
ex_low_day <- ex_daily |>
    filter(date >= ex_window_start, date < ex$start_date, price == ex$low_30) |>
    slice(1)

fig_example <- ggplot(ex_daily, aes(x = date, y = price)) +
    annotate("rect", xmin = ex_window_start, xmax = ex$start_date,
             ymin = -Inf, ymax = Inf, fill = blue, alpha = 0.12) +
    annotate("text", x = ex_window_start + 15, y = 284,
             label = "The 30 days before\nthe start date", size = 3, color = "gray25") +
    annotate("text", x = ex$start_date + 1, y = 192, hjust = 0,
             label = paste("Start date:", format(ex$start_date, "%b"),
                           as.numeric(format(ex$start_date, "%d"))),
             size = 3, color = "gray25") +
    geom_hline(yintercept = ex_extra$crossed_out, linetype = "dashed", color = "gray40") +
    annotate("text", x = as.Date("2026-09-01"), y = ex_extra$crossed_out + 5, hjust = 0, vjust = 0,
             label = paste0("Crossed-out price shown on Double 11: NT$", ex_extra$crossed_out),
             size = 3, color = "gray25") +
    geom_step(direction = "hv", color = blue, linewidth = 0.8) +
    annotate("text", x = as.Date("2026-09-01"), y = ex_extra$usual - 5, hjust = 0, vjust = 1,
             label = paste0("Usual price: NT$", ex_extra$usual), size = 3, color = "gray25") +
    annotate("point", x = ex_low_day$date, y = ex$low_30, color = blue, size = 2.5) +
    annotate("text", x = ex_low_day$date - 2, y = ex$low_30, hjust = 1,
             label = paste0("30-day low: NT$", ex$low_30), size = 3, color = "gray25") +
    annotate("point", x = nov11(2026), y = ex$d11_price, color = red, size = 3) +
    annotate("text", x = nov11(2026) + 3, y = 232, hjust = 0,
             label = paste0("Double 11\nprice: NT$", ex$d11_price),
             size = 3, color = "gray25") +
    expand_limits(x = as.Date("2026-11-30")) +
    scale_y_continuous(limits = c(185, 315), labels = \(x) paste0("NT$", x)) +
    labs(x = "2026", y = "Price at 15:07",
         caption = "Source: BigGo daily prices; crossed-out price from our Nov 11 scrape.")

# Figure 2: the two cases readers ask about. Top: the sale price starts early and
# stays (a mouse on PChome, 2026). Bottom: it comes, goes and comes back (water on
# momo, 2025).
case_levels <- c("Starts early and stays: PChome, Logitech mouse, 2026 (a real discount)",
                 "Comes and goes: momo, Taisun water, 2025 (not a real discount)")
cases <- tibble(year = c(2026, 2025), platform = c("pchome", "momo"),
                product_id = c("3C-007", "FOOD-023"),
                case = factor(case_levels, levels = case_levels),
                low_day = as.Date(c("2026-11-03", "2025-10-31"))) |>   # day to mark the low on
    inner_join(select(main, year, platform, product_id, d11_price, start_date, low_30, real),
               by = c("year", "platform", "product_id")) |>
    mutate(window_start = start_date - 30, d11 = nov11(year),
           pad = 0.14 * abs(c(100, 30)))      # label distance, in NT$
stopifnot(cases$real == c(1, 0))
case_daily <- biggo |>
    inner_join(select(cases, year, platform, product_id, case),
               by = c("year", "platform", "product_id"))
case_low <- case_daily |>
    inner_join(select(cases, case, low_day, low_30, pad), by = "case") |>
    filter(date == low_day)
stopifnot(nrow(case_low) == 2, case_low$price == case_low$low_30)

fig_cases <- ggplot(case_daily, aes(x = date, y = price)) +
    geom_rect(data = cases, aes(xmin = window_start, xmax = start_date, ymin = -Inf, ymax = Inf),
              inherit.aes = FALSE, fill = blue, alpha = 0.12) +
    geom_text(data = cases, aes(x = window_start + 13, y = (low_30 + d11_price) / 2 +
                                    if_else(real == 1, 0, 15)),
              label = "The 30 days before\nthe start date", size = 3, color = "gray25") +
    geom_step(direction = "hv", color = blue, linewidth = 0.8) +
    geom_point(data = case_low, color = blue, size = 2.5) +
    geom_text(data = case_low, aes(x = date - 2, y = price + if_else(price > 500, pad, 0),
                                   label = paste0("30-day low: NT$", low_30)),
              hjust = 1, size = 3, color = "gray25") +
    geom_point(data = cases, aes(x = d11, y = d11_price), color = red, size = 3) +
    geom_text(data = cases, aes(x = d11 + 2, y = d11_price + 1.6 * pad,
                                label = paste0("Double 11\nprice: NT$", d11_price)),
              hjust = 0, size = 3, color = "gray25") +
    geom_text(data = cases, aes(x = start_date + 1, y = d11_price - 1.3 * pad,
                                label = paste0("Start date: Nov ", as.numeric(format(start_date, "%d")))),
              hjust = 0, size = 3, color = "gray25") +
    facet_wrap(~ case, ncol = 1, scales = "free") +
    scale_x_date(date_breaks = "1 month", date_labels = "%b", expand = expansion(mult = c(0.02, 0.06))) +
    scale_y_continuous(labels = \(x) paste0("NT$", x), expand = expansion(mult = c(0.12, 0.2))) +
    labs(x = NULL, y = "Price at 15:07", caption = "Source: BigGo daily prices.") +
    theme(strip.text = element_text(hjust = 0, face = "bold", size = 9))

# Figure 3: where a 95% range comes from. The 1,000 redrawn shares for 2026.
share_draws <- main_draws |>
    filter(year == 2026) |>
    group_by(replicate) |>
    summarize(stat = mean(real))
range_2026 <- filter(headline, year == 2026)
fig_redraws <- ggplot(share_draws, aes(x = stat)) +
    annotate("rect", xmin = range_2026$lower, xmax = range_2026$upper, ymin = 0, ymax = Inf,
             fill = blue, alpha = 0.12) +
    geom_histogram(binwidth = 0.01, boundary = 0, fill = blue, color = "white", linewidth = 0.3) +
    geom_vline(xintercept = range_2026$share, color = red, linewidth = 0.8) +
    annotate("text", x = range_2026$share + 0.004, y = 132, hjust = 0,
             label = paste0("Our result: ", sprintf("%.1f%%", 100 * range_2026$share)),
             size = 3, color = "gray25") +
    annotate("text", x = range_2026$lower - 0.004, y = 70, hjust = 1,
             label = paste0("The middle 95%\nstarts at ", sprintf("%.1f%%", 100 * range_2026$lower)),
             size = 3, color = "gray25") +
    annotate("text", x = range_2026$upper + 0.004, y = 70, hjust = 0,
             label = paste0("and ends at ", sprintf("%.1f%%", 100 * range_2026$upper)),
             size = 3, color = "gray25") +
    scale_x_continuous(labels = \(x) paste0(100 * x, "%"), breaks = seq(0.1, 0.5, 0.05)) +
    coord_cartesian(xlim = c(0.12, 0.43), ylim = c(0, 140), expand = FALSE) +
    labs(x = "Share of real discounts in 2026, worked out again on each redraw",
         y = "Number of redraws", caption = "Source: 1,000 redraws of our 128 products.")

# Figure 4: how each listing's change is scored
change_levels <- c("+1: a real discount in 2026 only", "\u22121: a real discount in 2025 only",
                   "0: the same in both years")
fig_change <- year_change |>
    mutate(score = factor(case_when(change == 1 ~ change_levels[1], change == -1 ~ change_levels[2],
                                    .default = change_levels[3]), levels = rev(change_levels))) |>
    count(score) |>
    ggplot(aes(x = n, y = score, fill = score)) +
    geom_col(width = 0.6) +
    geom_text(aes(label = n), hjust = -0.3, size = 3.4, color = "gray10") +
    scale_fill_manual(values = setNames(c(blue, red, "gray80"), change_levels), guide = "none") +
    scale_x_continuous(breaks = seq(0, 100, 25), expand = expansion(mult = c(0, 0.1))) +
    labs(x = paste0("Number of listings (", n_main_listings, " in total)"), y = NULL,
         caption = "Source: BigGo daily prices and price-change records.") +
    theme(panel.grid.major.y = element_blank(), axis.text.y = element_text(size = 9, color = "gray10"))

# Figure 5: the main result, one bar per year split into the three outcomes
outcome_levels <- c("Real discount", "Changed, but not below the 30-day low",
                    "No change in 30 days")
fig_main <- main_shares |>
    mutate(outcome = factor(outcome, levels = rev(outcome_levels)),
           year = factor(year, levels = c(2026, 2025))) |>
    ggplot(aes(x = share, y = year, fill = outcome)) +
    geom_col(width = 0.6, color = "white", linewidth = 0.6) +
    geom_text(aes(label = paste0(round(100 * share), "%"),
                  color = outcome == "Real discount"),
              position = position_stack(vjust = 0.5), size = 3.4, show.legend = FALSE) +
    scale_fill_manual(values = c("Real discount" = blue,
                                 "Changed, but not below the 30-day low" = red,
                                 "No change in 30 days" = "gray80"),
                      breaks = outcome_levels) +
    scale_color_manual(values = c("TRUE" = "white", "FALSE" = "gray10")) +
    scale_x_continuous(labels = \(x) paste0(100 * x, "%"), expand = expansion(mult = c(0, 0.03))) +
    labs(x = paste0("Share of the ", n_main_listings, " listings"), y = NULL, fill = NULL,
         caption = "Source: BigGo daily prices and price-change records.") +
    theme(legend.position = "top", legend.justification = "left",
          panel.grid.major.y = element_blank())

# Figure 6: claimed discount against saving, one point per listing (2026)
fig_claims <- ggplot(extra, aes(x = claimed, y = saving)) +
    geom_abline(intercept = 0, slope = 1, linetype = "dashed", color = "gray40") +
    geom_hline(yintercept = 0, color = "gray60") +
    geom_point(color = blue, alpha = 0.6, size = 1.8) +
    annotate("point", x = ex_extra$claimed, y = ex_extra$saving, color = red, size = 2.5) +
    annotate("segment", x = 0.12, y = 0.29, xend = ex_extra$claimed - 0.006,
             yend = ex_extra$saving + 0.008, color = "gray40", linewidth = 0.3) +
    annotate("text", x = 0.02, y = 0.30, hjust = 0, vjust = 0,
             label = "The coffee in Figure 1", size = 3, color = "gray25") +
    annotate("text", x = 0.39, y = 0.43, hjust = 1, label = "Claim = saving",
             size = 3, color = "gray25") +
    annotate("text", x = 0.70, y = -0.10, hjust = 1,
             label = "Below the line: the claim\nis bigger than the saving",
             size = 3, color = "gray25") +
    scale_x_continuous(labels = \(x) paste0(100 * x, "%"), limits = c(0, 0.72)) +
    scale_y_continuous(labels = \(x) paste0(100 * x, "%"), limits = c(-0.15, 0.45)) +
    coord_equal() +
    labs(x = "Claimed discount (against the crossed-out price)",
         y = "Saving (against the usual price)",
         caption = "Source: our Nov 11, 2026 scrape (crossed-out prices) and BigGo daily prices.")

# Figure 7: the regression's gaps between groups, with their 95% ranges (Table 3)
gap_names <- c(platformpchome = "PChome (vs momo)",
               categoryAPPL = "Small appliances (vs electronics)",
               categoryBEAU = "Beauty (vs electronics)",
               categoryFOOD = "Snacks and drinks (vs electronics)",
               categoryHOME = "Home goods (vs electronics)",
               year2026 = "2026 (vs 2025)")
fig_gaps <- reg_table |>
    filter(term != "(Intercept)") |>
    mutate(gap = factor(gap_names[term], levels = rev(gap_names))) |>
    ggplot(aes(x = 100 * estimate, y = gap)) +
    geom_vline(xintercept = 0, linetype = "dashed", color = "gray40") +
    geom_segment(aes(x = 100 * lower, xend = 100 * upper, yend = gap), color = blue, linewidth = 0.8) +
    geom_point(color = blue, size = 2.8) +
    scale_x_continuous(breaks = seq(-20, 30, 10), limits = c(-21, 33),
                       labels = \(x) sub("^-", "\u2212", ifelse(x > 0, paste0("+", x), x))) +
    labs(x = "Gap in the share of real discounts (percentage points)", y = NULL,
         caption = "Dot: our estimate. Line: its 95% range. Dashed line: no gap.") +
    theme(panel.grid.major.y = element_blank(), axis.text.y = element_text(size = 9, color = "gray10"))

dir.create("figures", showWarnings = FALSE)
ggsave("figures/fig1-worked-example.png", fig_example, width = 6.5, height = 3.2, dpi = 300, bg = "white")
ggsave("figures/fig2-two-cases.png", fig_cases, width = 6.5, height = 4.6, dpi = 300, bg = "white")
ggsave("figures/fig3-redraws.png", fig_redraws, width = 6.5, height = 2.8, dpi = 300, bg = "white")
ggsave("figures/fig4-change-scores.png", fig_change, width = 6.5, height = 1.9, dpi = 300, bg = "white")
ggsave("figures/fig5-main-result.png", fig_main, width = 6.5, height = 2.4, dpi = 300, bg = "white")
ggsave("figures/fig6-claimed-vs-saving.png", fig_claims, width = 5.5, height = 3.6, dpi = 300, bg = "white")
ggsave("figures/fig7-group-gaps.png", fig_gaps, width = 6.5, height = 2.6, dpi = 300, bg = "white")

# ---- 12. Was Double 10 already as cheap? -------------------------------------

# Among listings whose price changed but did not go below the 30-day low: was
# the price on October 10 (Double 10), inside the window, already as low as the
# Double 11 price or lower?
double10 <- main |>
    filter(outcome == "Changed, but not below the 30-day low") |>
    left_join(biggo |>
                  filter(format(date, "%m-%d") == "10-10") |>
                  select(year, platform, product_id, oct10_price = price),
              by = c("year", "platform", "product_id")) |>
    mutate(oct10_in_window = start_date - as.Date(paste0(year, "-10-10")) <= 30,
           double10_as_cheap = oct10_in_window & oct10_price <= d11_price) |>
    group_by(year) |>
    summarize(listings = n(), double10_as_cheap = sum(double10_as_cheap))
