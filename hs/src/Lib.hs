{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs #-}
{-# LANGUAGE GADTSyntax #-}
module Lib
    ( someFunc
    ) where
import Control.Applicative (Alternative ((<|>), empty))
import Data.List (inits, tails)

(|>) :: a -> (a -> b) -> b
(|>) = flip ($)

data Seq a where
    SeqEmpty :: Seq a
    -- x > [...]
    SeqInsert :: Seq a -> a -> Seq a
    -- [...] < x
    SeqAppend :: Seq a -> a -> Seq a
    -- [...] . [...]
    SeqConcat :: Seq a -> Seq a -> Seq a
    deriving (Eq, Show)
    
instance Semigroup (Seq a) where
    (<>) :: Seq a -> Seq a -> Seq a
    SeqEmpty <> x = x
    x <> SeqEmpty = x
    SeqInsert xs x <> ys = SeqInsert (xs <> ys) x
    SeqAppend xs x <> ys = SeqConcat xs (SeqInsert ys x)
    SeqConcat xs ys <> zs = SeqConcat xs (ys <> zs)

seqHead :: Seq a -> Maybe a
seqHead SeqEmpty = Nothing
seqHead (SeqAppend x _) = seqHead x
seqHead (SeqInsert _ x) = Just x
seqHead (SeqConcat x y) = seqHead x <|> seqHead y

seqInit :: Seq a -> Maybe (Seq a)
seqInit SeqEmpty = Nothing
seqInit (SeqAppend xs x) = Just xs
seqInit (SeqInsert xs x) = case seqInit xs of
    Just ys -> Just (SeqInsert ys x)
    Nothing -> Just SeqEmpty
seqInit (SeqConcat xs ys) = case seqInit ys of
    Just zs -> Just (xs <> zs)
    Nothing -> seqInit xs

seqTail :: Seq a -> Maybe (Seq a)
seqTail SeqEmpty = Nothing
seqTail (SeqAppend xs x) = case seqTail xs of
    Just ys -> Just (SeqAppend ys x)
    Nothing -> Just SeqEmpty
seqTail (SeqInsert xs _) = Just xs
seqTail (SeqConcat xs ys) = case seqTail ys of
    Just zs -> Just (xs <> zs)
    Nothing -> seqTail xs

seqLast :: Seq a -> Maybe a
seqLast SeqEmpty = Nothing
seqLast (SeqInsert x _) = seqLast x
seqLast (SeqAppend _ x) = Just x
seqLast (SeqConcat xs ys) = seqLast ys <|> seqLast xs

seqToList :: Seq a -> [a]
seqToList SeqEmpty = []
seqToList (SeqInsert xs x) = x:seqToList xs
seqToList (SeqAppend xs x) = seqToList xs <> [x]
seqToList (SeqConcat xs ys) = seqToList xs <> seqToList ys

partitions :: [a] -> [([a], [a])]
partitions xs = zip (inits xs) (tails xs)


data Pattern where
    Var :: String -> Pattern
    Mut :: String -> Pattern
    Lit :: Object -> Pattern
    SeqP :: Seq Pattern -> Pattern
    Concat :: Pattern -> Pattern -> Pattern
    deriving (Show)

data Object where
  Int :: Int -> Object
  String :: String -> Object
  SeqO :: Seq Object -> Object
  deriving (Eq, Show)

data Operation pattern
    = Nop pattern
    -- | Def String (Operation pattern)
    -- | Exe String
    | Get pattern
    | Set pattern
    | All (Operation pattern) (Operation pattern)
    | Any (Operation pattern) (Operation pattern)
    | One (Operation pattern) (Operation pattern)
    | New (Operation pattern)
    deriving (Show)

class StateM a where
    getObject :: a -> Object
    setObject :: Object -> a -> a
    getVar :: String -> a -> Maybe Object
    setVar :: String -> Object -> a -> a
    newBindings :: a -> a
    oldBindings :: a -> a

newtype State = State (Object, [[(String, Object)]])
    deriving (Show)

instance StateM State where
    getObject :: State -> Object
    getObject (State (o, _)) = o

    setObject :: Object -> State -> State
    setObject o (State (_, b)) = State (o, b)

    getVar :: String -> State -> Maybe Object
    getVar v (State (_, bs:_)) = lookup v bs
    getVar _ _ =  Nothing

    setVar :: String -> Object -> State -> State
    setVar v x (State (o, bs:bss)) = State (o, bs':bss)
        where bs' = (v, x):bs
    setVar v x (State (o, _)) = State (o, [[(v, x)]])

    newBindings :: State -> State
    newBindings (State (o, bss)) = State (o, []:bss)

    oldBindings :: State -> State
    oldBindings (State (o, _:bss)) = State (o, bss)
    oldBindings s = s


setObjectM :: (StateM a, Functor m) => Object -> m a -> m a
setObjectM o = fmap (setObject o)

updateObject :: (StateM a) => (Object -> Object) -> a -> a
updateObject f state = setObject (f . getObject $ state) state

updateObjectM :: (StateM a, Functor m) => (Object -> Object) -> m a -> m a
updateObjectM f = fmap (updateObject f)


-- Depth First Find

newtype DFF a = DFF (Maybe a)
    deriving (Applicative, Functor, Monoid, Show)

instance Semigroup (DFF a) where
    (<>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <> _ = DFF (Just a)
    _ <> DFF (Just a) = DFF (Just a)
    _ <> _ = DFF Nothing

instance Alternative DFF where
    empty :: DFF a
    empty = DFF Nothing

    (<|>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <|> _ = DFF (Just a)
    _ <|> DFF (Just a) = DFF (Just a)
    _ <|> _ = DFF Nothing

instance Monad DFF where
    return :: a -> DFF a
    return = pure

    (>>=) :: DFF a -> (a -> DFF b) -> DFF b
    DFF (Just a) >>= f = f a
    DFF Nothing >>= _ = DFF Nothing

instance MonadFail DFF where
    fail :: String -> DFF a
    fail _ = DFF Nothing


-- Depth First Search

newtype DFS a = DFS [a]
    deriving (Applicative, Functor, Monad, Monoid, Semigroup, Show)

instance Alternative DFS where
    empty :: DFS a
    empty = DFS []

    (<|>) :: DFS a -> DFS a -> DFS a
    DFS [] <|> DFS xs = DFS xs
    DFS xs <|> _ = DFS xs

instance MonadFail DFS where
    fail :: String -> DFS a
    fail _ = DFS []


-- Evaluation

evalGet :: (StateM a, MonadFail m) => Pattern -> m a -> m a
evalGet (Lit o) m = setObject o <$> m

evalGet (Var v) m = do
    state <- m
    case getVar v state of
        Just o -> return $ setObject o state
        Nothing -> fail ""

evalGet (Mut v) m = do
    state <- m
    case getVar v state of
        Just o -> return $ setObject o state
        Nothing -> fail ""

evalGet (SeqP SeqEmpty) m =
    setObjectM (SeqO SeqEmpty) m

evalGet (SeqP (SeqInsert SeqEmpty phead)) m =
    updateObjectM (SeqO . SeqInsert SeqEmpty) $ evalGet phead m

evalGet (SeqP (SeqInsert ptail phead)) m = do
    state1 <- evalGet phead m
    let ohead = getObject state1
    state2 <- evalGet (SeqP ptail) (return state1)
    case getObject state2 of
        SeqO otail -> return $ setObject (SeqO (SeqInsert otail ohead)) state2
        _ -> fail ""

evalGet (SeqP (SeqAppend SeqEmpty phead )) m =
    updateObjectM (SeqO . SeqAppend SeqEmpty) $ evalGet phead m
    
evalGet (SeqP (SeqAppend ptail phead )) m = do
    state1 <- evalGet phead m
    let ohead = getObject state1
    state2 <- evalGet (SeqP ptail) (return state1)
    case getObject state2 of
        SeqO otail -> return $ setObject (SeqO (SeqAppend otail ohead)) state2
        _ -> fail ""
        
evalGet (SeqP (SeqConcat xs ys)) m = do
    state1 <- evalGet (SeqP xs) m
    let object1 = getObject state1
    case object1 of
        (SeqO x) -> do
            state2 <- evalGet (SeqP ys) (return state1)
            let object2 = getObject state2
            case object2 of
                (SeqO y) -> return $ setObject (SeqO (SeqConcat x y)) state2
                _ -> fail ""
        _ -> fail ""

--

evalSet :: (StateM a, MonadFail m) => Pattern -> m a -> m a

evalSet (Lit object) m = do
    state <- m
    if object == getObject state then
        return state
    else
        fail ""

evalSet (Var v) m = do
    state <- m
    let object1 = getObject state
    case getVar v state of
        Just object2 -> if object1 == object2 then return state else fail ""
        Nothing -> return (setVar v object1 state)

evalSet (Mut v) m = do
    state <- m
    return $ setVar v (getObject state) state

evalSet (SeqP SeqEmpty) m = do
    state <- m
    case getObject state of
        SeqO SeqEmpty -> return state
        _ -> fail ""

evalSet (SeqP (SeqInsert SeqEmpty phead)) m = do
    state <- m
    let object = getObject state
    setObjectM object $ evalSet phead $ case object of
        SeqO (SeqInsert SeqEmpty ohead) ->
            setObjectM ohead $ return state
        SeqO (SeqAppend SeqEmpty olast) ->
            setObjectM olast $ return state
        _ -> fail ""

evalSet (SeqP (SeqInsert phead ptail)) m = do
    state <- m
    let object = getObject state
    setObjectM object $ case object of
        SeqO x -> case (seqHead x, seqTail x) of
            (Just ohead, Just otail) ->
                setObjectM ohead (return state)
                |> evalSet (SeqP phead)
                |> setObjectM (SeqO otail) 
                |> evalSet ptail
            _ -> fail ""
        _ -> fail ""

evalSet (SeqP (SeqConcat as SeqEmpty)) m = evalSet (SeqP as) m
evalSet (SeqP (SeqConcat SeqEmpty bs)) m = evalSet (SeqP bs) m
--

eval :: (StateM a, MonadFail m, Alternative m, Semigroup (m a)) => Operation Pattern -> m a -> m a
eval (Nop _) m = m
eval (Get p) m = evalGet p m
eval (Set p) m = evalSet p m
eval (One op1 op2) m = eval op1 m <|> eval op2 m
eval (Any op1 op2) m = eval op1 m <> eval op2 m
eval (All op1 op2) m = eval op1 m >>= (eval op2 . return)
eval (New op) m = m >>= eval op . return . newBindings <$> oldBindings

newState :: Object -> State
newState o = State (o, [[]])

newDFF :: Object -> DFF State
newDFF = pure . newState

newDFS :: Object -> DFS State
newDFS = pure . newState

example = eval op (newDFS $ Int 10)
    where
        op = All (All (All get10 setX) (All get11 setY)) getXs
        get10 = Get $ Lit (Int 10)
        get11 = Get $ Lit (Int 11)
        getXs = Get $ SeqP (SeqInsert (SeqInsert SeqEmpty (Var "Y")) (Var "X"))
        setX = Set $ Var "X"
        setY = Set $ Var "Y"


someFunc :: IO ()
someFunc = putStrLn "Hello"