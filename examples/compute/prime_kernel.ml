let count limit =
  let composite = Bytes.make (limit + 1) '\000' in
  let divisor = ref 2 in
  while !divisor <= limit / !divisor do
    if Bytes.get composite !divisor = '\000' then (
      let multiple = ref (!divisor * !divisor) in
      while !multiple <= limit do
        Bytes.set composite !multiple '\001';
        multiple := !multiple + !divisor
      done
    );
    incr divisor
  done;
  let primes = ref 0 in
  for value = 2 to limit do
    if Bytes.get composite value = '\000' then incr primes
  done;
  !primes
