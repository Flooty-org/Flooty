function is_prime(n)
    if n < 2
        return false
    elseif n == 2
        return true
    elseif n % 2 == 0
        return false
    else
        for i in 3:floor(sqrt(n))
            if n % i == 0
                return false
            end
        end
        return true
    end
end